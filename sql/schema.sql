BEGIN;
CREATE SCHEMA IF NOT EXISTS credit;

CREATE TABLE credit.borrowers (
    borrower_id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name TEXT,
    city TEXT,
    state TEXT,
    postal_code TEXT,
    employee_count INTEGER CHECK (employee_count >= 0)
);

CREATE TABLE credit.banks (
    bank_id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name TEXT NOT NULL,
    state TEXT,
    UNIQUE NULLS NOT DISTINCT (name, state)
);

CREATE TABLE credit.industries (
    naics_code TEXT PRIMARY KEY CHECK (naics_code ~ '^[0-9]{6}$'),
    name TEXT
);

CREATE TABLE credit.loans (
    loan_id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source_loan_number TEXT UNIQUE,
    borrower_id INTEGER NOT NULL REFERENCES credit.borrowers(borrower_id),
    bank_id INTEGER REFERENCES credit.banks(bank_id),
    naics_code TEXT REFERENCES credit.industries(naics_code),
    amount NUMERIC(14, 2) NOT NULL CHECK (amount > 0),
    approved_on DATE,
    disbursed_on DATE,
    term_months INTEGER CHECK (term_months >= 0),
    status TEXT NOT NULL CHECK (status IN ('active', 'paid', 'charged_off', 'unknown')),
    outstanding_amount NUMERIC(14, 2) CHECK (outstanding_amount >= 0)
);

CREATE TABLE credit.borrower_financials (
    borrower_id INTEGER REFERENCES credit.borrowers(borrower_id),
    report_year INTEGER,
    revenue NUMERIC(14, 2) NOT NULL CHECK (revenue >= 0),
    net_profit NUMERIC(14, 2) NOT NULL,
    PRIMARY KEY (borrower_id, report_year)
);

CREATE TABLE credit.collaterals (
    collateral_id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    loan_id INTEGER NOT NULL REFERENCES credit.loans(loan_id),
    kind TEXT NOT NULL,
    appraised_value NUMERIC(14, 2) NOT NULL CHECK (appraised_value > 0)
);

CREATE TABLE credit.guarantors (
    guarantor_id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    full_name TEXT NOT NULL
);

CREATE TABLE credit.loan_guarantors (
    loan_id INTEGER REFERENCES credit.loans(loan_id),
    guarantor_id INTEGER REFERENCES credit.guarantors(guarantor_id),
    guarantee_amount NUMERIC(14, 2) NOT NULL CHECK (guarantee_amount > 0),
    PRIMARY KEY (loan_id, guarantor_id)
);

CREATE TABLE credit.audit_log (
    audit_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    changed_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    changed_by TEXT NOT NULL,
    table_schema TEXT NOT NULL,
    table_name TEXT NOT NULL,
    operation TEXT NOT NULL,
    old_data JSONB,
    new_data JSONB,
    CHECK (
        (operation = 'INSERT' AND old_data IS NULL AND new_data IS NOT NULL)
        OR (operation = 'UPDATE' AND old_data IS NOT NULL AND new_data IS NOT NULL)
        OR (operation = 'DELETE' AND old_data IS NOT NULL AND new_data IS NULL)
    )
);

CREATE INDEX idx_financials_year_profit ON credit.borrower_financials (report_year, net_profit DESC);
CREATE INDEX idx_loans_borrower ON credit.loans (borrower_id);
CREATE INDEX idx_collaterals_loan ON credit.collaterals (loan_id);

COMMIT;

