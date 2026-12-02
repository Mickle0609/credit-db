\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = pg_temp, public, pg_catalog;

-- One-time seed. Preserve existing project data on accidental reruns.
LOCK TABLE credit.borrowers, credit.banks, credit.industries, credit.loans,
    credit.borrower_financials, credit.collaterals, credit.guarantors,
    credit.loan_guarantors IN SHARE ROW EXCLUSIVE MODE;

DO $$
BEGIN
    IF EXISTS (SELECT FROM credit.borrowers) OR EXISTS (SELECT FROM credit.banks)
        OR EXISTS (SELECT FROM credit.industries) OR EXISTS (SELECT FROM credit.loans)
        OR EXISTS (SELECT FROM credit.borrower_financials)
        OR EXISTS (SELECT FROM credit.collaterals) OR EXISTS (SELECT FROM credit.guarantors)
        OR EXISTS (SELECT FROM credit.loan_guarantors) THEN
        RAISE EXCEPTION 'Seed requires empty target tables';
    END IF;
    IF NOT EXISTS (SELECT FROM public.stg_sba_loans) THEN
        RAISE EXCEPTION 'Staging table is empty';
    END IF;
END $$;

-- The verified historical file spans both centuries. YY is interpreted
-- as 1950–1999 for YY >= 50, and as 2000–2049 otherwise.
CREATE FUNCTION pg_temp.sba_date(value text) RETURNS date
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT to_date(
        left($1, -2) ||
        CASE WHEN right($1, 2)::integer >= 50 THEN '19' ELSE '20' END ||
        right($1, 2),
        'DD-Mon-YYYY'
    )
$$;

CREATE TEMP TABLE seed_source ON COMMIT DROP AS
WITH cleaned AS (
    SELECT nullif(btrim(loannr_chkdgt), '') AS source_loan_number,
           nullif(btrim(name), '') AS borrower_name,
           nullif(btrim(city), '') AS city,
           nullif(btrim(state), '') AS state,
           nullif(btrim(zip), '') AS postal_code,
           nullif(btrim(noemp), '')::integer AS employee_count,
           nullif(btrim(bank), '') AS bank_name,
           nullif(btrim(bankstate), '') AS bank_state,
           CASE WHEN btrim(naics) ~ '^[0-9]{6}$' THEN btrim(naics) END AS naics_code,
           translate(grappv, '$, ', '')::numeric(14, 2) AS amount,
           pg_temp.sba_date(nullif(btrim(approvaldate), '')) AS approved_on,
           pg_temp.sba_date(nullif(btrim(disbursementdate), '')) AS disbursed_on,
           nullif(btrim(term), '')::integer AS term_months,
           CASE btrim(mis_status)
               WHEN 'P I F' THEN 'paid'
               WHEN 'CHGOFF' THEN 'charged_off'
               ELSE 'unknown'
           END AS status,
           nullif(translate(balancegross, '$, ', ''), '')::numeric(14, 2) AS outstanding_amount
    FROM public.stg_sba_loans
)
SELECT *,
       -- Name and location approximate a borrower identifier in this CSV.
       -- Missing names are kept separate by the source loan number.
       jsonb_build_array(borrower_name, city, state, postal_code,
           CASE WHEN borrower_name IS NULL THEN source_loan_number END) AS borrower_key,
       jsonb_build_array(bank_name, bank_state) AS bank_key
FROM cleaned;

ALTER TABLE seed_source ADD PRIMARY KEY (source_loan_number);

CREATE TEMP TABLE seed_borrowers ON COMMIT DROP AS
SELECT DISTINCT ON (borrower_key)
       borrower_key, borrower_name, city, state, postal_code, employee_count
FROM seed_source
ORDER BY borrower_key, approved_on DESC NULLS LAST, source_loan_number DESC;

ALTER TABLE seed_borrowers ADD PRIMARY KEY (borrower_key);
ALTER TABLE seed_borrowers ADD COLUMN borrower_id integer;
UPDATE seed_borrowers
SET borrower_id = nextval(pg_get_serial_sequence('credit.borrowers', 'borrower_id'));

INSERT INTO credit.borrowers (borrower_id, name, city, state, postal_code, employee_count)
OVERRIDING SYSTEM VALUE
SELECT borrower_id, borrower_name, city, state, postal_code, employee_count
FROM seed_borrowers;

INSERT INTO credit.banks (name, state)
SELECT DISTINCT bank_name, bank_state
FROM seed_source
WHERE bank_name IS NOT NULL;

CREATE TEMP TABLE seed_banks ON COMMIT DROP AS
SELECT bank_id, jsonb_build_array(name, state) AS bank_key
FROM credit.banks;
ALTER TABLE seed_banks ADD PRIMARY KEY (bank_key);

INSERT INTO credit.industries (naics_code)
SELECT DISTINCT naics_code FROM seed_source WHERE naics_code IS NOT NULL;

ANALYZE seed_source;
ANALYZE seed_borrowers;
ANALYZE seed_banks;

INSERT INTO credit.loans (
    source_loan_number, borrower_id, bank_id, naics_code, amount,
    approved_on, disbursed_on, term_months, status, outstanding_amount
)
SELECT s.source_loan_number, b.borrower_id, k.bank_id, s.naics_code, s.amount,
       s.approved_on, s.disbursed_on, s.term_months, s.status, s.outstanding_amount
FROM seed_source AS s
JOIN seed_borrowers AS b USING (borrower_key)
LEFT JOIN seed_banks AS k USING (bank_key);

DO $$
BEGIN
    IF (SELECT count(*) FROM credit.loans) <> (SELECT count(*) FROM seed_source) THEN
        RAISE EXCEPTION 'Seed loan count differs from source';
    END IF;
END $$;

-- Synthetic teaching data. Revenue and profit have no source CSV columns.
INSERT INTO credit.borrower_financials (borrower_id, report_year, revenue, net_profit)
SELECT borrower_id, 2025,
       max(amount) * (2 + borrower_id % 4),
       max(amount) * ((borrower_id % 16) - 3) / 10
FROM credit.loans
GROUP BY borrower_id;

-- Synthetic collateral is attached to a deterministic sample of source loans.
INSERT INTO credit.collaterals (loan_id, kind, appraised_value)
SELECT loan_id, 'equipment', greatest(0.01, amount *
    CASE WHEN loan_id % 200 = 0 THEN 0.60 ELSE 0.90 END)
FROM credit.loans
WHERE loan_id % 100 = 0;

-- Synthetic guarantors share no identifiers or names with real people.
CREATE TEMP TABLE seed_guarantees ON COMMIT DROP AS
SELECT loan_id, amount,
       nextval(pg_get_serial_sequence('credit.guarantors', 'guarantor_id'))::integer AS guarantor_id
FROM credit.loans
WHERE loan_id % 200 = 0;

INSERT INTO credit.guarantors (guarantor_id, full_name)
OVERRIDING SYSTEM VALUE
SELECT guarantor_id, 'Synthetic guarantor ' || guarantor_id FROM seed_guarantees;

INSERT INTO credit.loan_guarantors (loan_id, guarantor_id, guarantee_amount)
SELECT loan_id, guarantor_id, greatest(0.01, amount * 0.30) FROM seed_guarantees;

ANALYZE credit.borrowers;
ANALYZE credit.banks;
ANALYZE credit.industries;
ANALYZE credit.loans;
ANALYZE credit.borrower_financials;
ANALYZE credit.collaterals;
ANALYZE credit.guarantors;
ANALYZE credit.loan_guarantors;
COMMIT;

SELECT (SELECT count(*) FROM public.stg_sba_loans) AS source_rows,
       (SELECT count(*) FROM credit.loans) AS loans,
       (SELECT count(*) FROM credit.borrowers) AS borrowers,
       (SELECT count(*) FROM credit.banks) AS banks,
       (SELECT count(*) FROM credit.industries) AS industries,
       (SELECT count(*) FROM credit.borrower_financials) AS synthetic_financials,
       (SELECT count(*) FROM credit.collaterals) AS synthetic_collaterals,
       (SELECT count(*) FROM credit.guarantors) AS synthetic_guarantors;

