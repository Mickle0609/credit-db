-- Report objects. Run this section after schema.sql and seed.sql.
BEGIN;

CREATE OR REPLACE VIEW credit.v_loan_collateral AS
WITH collateral_totals AS (
    SELECT loan_id, sum(appraised_value) AS collateral_value
    FROM credit.collaterals
    GROUP BY loan_id
)
SELECT l.loan_id, l.amount,
       coalesce(c.collateral_value, 0) AS collateral_value,
       coalesce(c.collateral_value, 0) / l.amount AS coverage_ratio
FROM credit.loans AS l
LEFT JOIN collateral_totals AS c USING (loan_id);

-- Keep the debt definition shared by the reports and the future risk function.
-- Paid contracts contribute zero. A missing balance on any other contract
-- makes the borrower's total debt unknown.
CREATE OR REPLACE VIEW credit.v_borrower_credit_profile AS
WITH latest_financials AS (
    SELECT DISTINCT ON (borrower_id)
           borrower_id, report_year, revenue, net_profit
    FROM credit.borrower_financials
    ORDER BY borrower_id, report_year DESC
),
balances AS (
    SELECT borrower_id, count(*) AS loan_count,
           count(*) FILTER (
               WHERE status <> 'paid' AND outstanding_amount IS NULL
           ) AS missing_balance_count,
           sum(outstanding_amount) FILTER (WHERE status <> 'paid') AS known_debt
    FROM credit.loans
    GROUP BY borrower_id
),
profile AS (
    SELECT b.borrower_id, f.report_year, f.revenue, f.net_profit,
           coalesce(d.loan_count, 0) AS loan_count,
           coalesce(d.missing_balance_count, 0) AS missing_balance_count,
           CASE WHEN coalesce(d.missing_balance_count, 0) = 0
                THEN coalesce(d.known_debt, 0) END AS outstanding_debt
    FROM credit.borrowers AS b
    LEFT JOIN latest_financials AS f USING (borrower_id)
    LEFT JOIN balances AS d USING (borrower_id)
)
SELECT borrower_id, report_year, revenue, net_profit,
       loan_count, missing_balance_count, outstanding_debt,
       outstanding_debt / nullif(revenue, 0) AS debt_to_revenue,
       CASE
           WHEN outstanding_debt IS NULL OR revenue IS NULL OR revenue = 0 THEN 'UNKNOWN'
           WHEN outstanding_debt / revenue > 0.50 THEN 'HIGH'
           WHEN outstanding_debt / revenue >= 0.25 THEN 'MEDIUM'
           ELSE 'LOW'
       END AS risk_level
FROM profile;

CREATE MATERIALIZED VIEW IF NOT EXISTS credit.mv_borrower_risk AS
SELECT borrower_id, report_year, revenue, net_profit,
       loan_count, missing_balance_count, outstanding_debt,
       debt_to_revenue, risk_level
FROM credit.v_borrower_credit_profile
WITH NO DATA;

REFRESH MATERIALIZED VIEW credit.mv_borrower_risk;
COMMIT;

-- report 1: five most profitable borrowers in the latest reporting year.
-- Aggregate balances independently so several contracts do not duplicate profit.
WITH last_report_year AS (
    SELECT max(report_year) AS report_year FROM credit.borrower_financials
),
top_borrowers AS (
    SELECT f.borrower_id, f.report_year, f.net_profit
    FROM credit.borrower_financials AS f
    JOIN last_report_year AS y USING (report_year)
    ORDER BY f.net_profit DESC, f.borrower_id
    LIMIT 5
),
loan_totals AS (
    SELECT l.borrower_id,
           count(*) FILTER (
               WHERE l.status <> 'paid' AND l.outstanding_amount IS NULL
           ) AS missing_balance_count,
           sum(l.outstanding_amount) FILTER (WHERE l.status <> 'paid') AS known_debt
    FROM credit.loans AS l
    JOIN top_borrowers AS t USING (borrower_id)
    GROUP BY l.borrower_id
)
SELECT t.borrower_id, t.report_year, t.net_profit,
       CASE WHEN coalesce(d.missing_balance_count, 0) = 0
            THEN coalesce(d.known_debt, 0) END AS outstanding_debt
FROM top_borrowers AS t
LEFT JOIN loan_totals AS d USING (borrower_id)
ORDER BY t.net_profit DESC, t.borrower_id;

-- report 2: all contracts with recorded collateral below 80% of approval.
-- The CTE in v_loan_collateral aggregates all collateral items per loan.
-- Absence of recorded collateral counts as zero coverage in this report.
SELECT loan_id, amount, collateral_value, round(coverage_ratio * 100, 2) AS coverage_pct
FROM credit.v_loan_collateral
WHERE collateral_value < amount * 0.80
ORDER BY loan_id;

-- report 3: most active lenders by number of contracts and approved amount.
SELECT b.bank_id, b.name AS bank_name, b.state, count(*) AS loan_count,
       sum(l.amount) AS approved_total
FROM credit.loans AS l
JOIN credit.banks AS b USING (bank_id)
GROUP BY b.bank_id, b.name, b.state
ORDER BY loan_count DESC, b.bank_id
LIMIT 10;

-- report 4: rank sectors in a specified approval year by number of loans.
WITH sector_totals AS (
    SELECT naics_code, count(*) AS loan_count, sum(amount) AS approved_total
    FROM credit.loans
    WHERE approved_on >= DATE '2007-01-01' AND approved_on < DATE '2008-01-01'
      AND naics_code IS NOT NULL
    GROUP BY naics_code
)
SELECT naics_code, loan_count, approved_total,
       dense_rank() OVER (ORDER BY loan_count DESC) AS volume_rank
FROM sector_totals
ORDER BY volume_rank, naics_code
LIMIT 15;

-- report 5: charge-off share among contracts with either final outcome.
WITH outcomes AS (
    SELECT date_trunc('year', approved_on)::date AS approval_year,
           count(*) FILTER (WHERE status = 'paid') AS paid_count,
           count(*) FILTER (WHERE status = 'charged_off') AS charged_off_count
    FROM credit.loans
    WHERE approved_on IS NOT NULL
    GROUP BY 1
)
SELECT approval_year, paid_count, charged_off_count,
       round(100.0 * charged_off_count / nullif(paid_count + charged_off_count, 0), 2)
           AS charged_off_pct
FROM outcomes
ORDER BY approval_year;

-- report 6: guarantees recorded for a single contract and their total.
SELECT l.loan_id, l.amount, count(g.guarantor_id) AS guarantor_count,
       coalesce(sum(g.guarantee_amount), 0) AS guaranteed_total
FROM credit.loans AS l
LEFT JOIN credit.loan_guarantors AS g USING (loan_id)
WHERE l.loan_id = 200
GROUP BY l.loan_id, l.amount;

-- report 7: summary of the last materialized snapshot of borrower risk.
SELECT risk_level, count(*) AS borrowers, round(avg(debt_to_revenue), 4) AS avg_debt_to_revenue
FROM credit.mv_borrower_risk
GROUP BY risk_level
ORDER BY risk_level;

