BEGIN;

-- Сначала выполните раздел создания представлений из queries.sql.
-- Функция использует актуальный профиль, который также служит источником витрины.
CREATE OR REPLACE FUNCTION credit.borrower_risk(p_borrower_id integer)
RETURNS text
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_risk text;
BEGIN
    SELECT p.risk_level INTO v_risk
    FROM credit.v_borrower_credit_profile AS p
    WHERE p.borrower_id = p_borrower_id;

    RETURN coalesce(v_risk, 'UNKNOWN');
END;
$$;

-- Год отчётности: календарный год перед датой одобрения кредита.
-- При изменении только статуса или остатка условия выдачи не пересматриваются.
CREATE OR REPLACE FUNCTION credit.check_loan_revenue_limit()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_report_year integer;
    v_revenue numeric;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF NEW.borrower_id IS NOT DISTINCT FROM OLD.borrower_id
           AND NEW.approved_on IS NOT DISTINCT FROM OLD.approved_on
           AND NEW.amount IS NOT DISTINCT FROM OLD.amount THEN
            RETURN NEW;
        END IF;
    END IF;

    IF NEW.approved_on IS NULL THEN
        RAISE EXCEPTION USING
            ERRCODE = '23514',
            MESSAGE = 'Для проверки лимита укажите дату одобрения кредита';
    END IF;

    v_report_year := extract(year FROM NEW.approved_on)::integer - 1;

    SELECT f.revenue INTO v_revenue
    FROM credit.borrower_financials AS f
    WHERE f.borrower_id = NEW.borrower_id AND f.report_year = v_report_year
    FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION USING
            ERRCODE = '23514',
            MESSAGE = format(
                'Нет выручки за %s год для заёмщика %s',
                v_report_year, NEW.borrower_id
            );
    END IF;

    IF v_revenue = 'NaN'::numeric THEN
        RAISE EXCEPTION USING
            ERRCODE = '23514',
            MESSAGE = format('Некорректная выручка за %s год для заёмщика %s',
                             v_report_year, NEW.borrower_id);
    END IF;

    IF NEW.amount > v_revenue * 0.50 THEN
        RAISE EXCEPTION USING
            ERRCODE = '23514',
            MESSAGE = format(
                'Сумма кредита %s превышает лимит для заёмщика %s',
                NEW.amount, NEW.borrower_id
            ),
            DETAIL = format('Выручка за %s: %s, лимит 50%%: %s',
                            v_report_year, v_revenue, trunc(v_revenue * 0.50, 2));
    END IF;

    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION credit.check_loan_revenue_limit() FROM PUBLIC;

CREATE OR REPLACE TRIGGER check_loan_revenue_limit
BEFORE INSERT OR UPDATE ON credit.loans
FOR EACH ROW EXECUTE FUNCTION credit.check_loan_revenue_limit();

-- Права на запись в журнал есть у владельца функции. Ролям приложения
-- не требуется прямой INSERT в audit_log.
CREATE OR REPLACE FUNCTION credit.log_row_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_actor text;
    v_old jsonb;
    v_new jsonb;
BEGIN
    -- Учитываем SET ROLE, а при обычном входе записываем имя сессии.
    v_actor := coalesce(nullif(current_setting('role'), 'none'), session_user::text);

    IF TG_OP <> 'INSERT' THEN
        v_old := to_jsonb(OLD);
    END IF;
    IF TG_OP <> 'DELETE' THEN
        v_new := to_jsonb(NEW);
    END IF;

    INSERT INTO credit.audit_log (
        changed_by, table_schema, table_name, operation, old_data, new_data
    )
    VALUES (v_actor, TG_TABLE_SCHEMA, TG_TABLE_NAME, TG_OP, v_old, v_new);

    -- Для AFTER-триггера возвращаемое значение не используется.
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION credit.log_row_change() FROM PUBLIC;

CREATE OR REPLACE TRIGGER audit_row_change
AFTER INSERT OR UPDATE OR DELETE ON credit.borrowers
FOR EACH ROW EXECUTE FUNCTION credit.log_row_change();

CREATE OR REPLACE TRIGGER audit_row_change
AFTER INSERT OR UPDATE OR DELETE ON credit.borrower_financials
FOR EACH ROW EXECUTE FUNCTION credit.log_row_change();

CREATE OR REPLACE TRIGGER audit_row_change
AFTER INSERT OR UPDATE OR DELETE ON credit.loans
FOR EACH ROW EXECUTE FUNCTION credit.log_row_change();

CREATE OR REPLACE TRIGGER audit_row_change
AFTER INSERT OR UPDATE OR DELETE ON credit.collaterals
FOR EACH ROW EXECUTE FUNCTION credit.log_row_change();

CREATE OR REPLACE TRIGGER audit_row_change
AFTER INSERT OR UPDATE OR DELETE ON credit.guarantors
FOR EACH ROW EXECUTE FUNCTION credit.log_row_change();

CREATE OR REPLACE TRIGGER audit_row_change
AFTER INSERT OR UPDATE OR DELETE ON credit.loan_guarantors
FOR EACH ROW EXECUTE FUNCTION credit.log_row_change();

-- Библиотека предзагружается настройкой shared_preload_libraries в Docker Compose.
CREATE EXTENSION IF NOT EXISTS pg_stat_statements WITH SCHEMA public;

COMMIT;

-- Наиболее частые запросы текущей базы.
SELECT calls, round(total_exec_time::numeric, 2) AS total_ms,
       left(query, 200) AS query_sample
FROM public.pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
ORDER BY calls DESC, total_exec_time DESC
LIMIT 10;

-- Наиболее ресурсоёмкие запросы по суммарному времени исполнения.
SELECT calls, round(total_exec_time::numeric, 2) AS total_ms,
       round(mean_exec_time::numeric, 2) AS mean_ms,
       shared_blks_hit, shared_blks_read, left(query, 200) AS query_sample
FROM public.pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
ORDER BY total_exec_time DESC, calls DESC
LIMIT 10;

-- Использование индексов в схеме credit.
SELECT relname AS table_name, indexrelname AS index_name,
       idx_scan AS scans, idx_tup_read AS index_entries_read,
       idx_tup_fetch AS table_rows_fetched,
       pg_size_pretty(pg_relation_size(indexrelid)) AS index_size
FROM pg_stat_user_indexes
WHERE schemaname = 'credit'
ORDER BY idx_scan DESC NULLS LAST, table_name, index_name;

-- Объём самих отношений, индексов и всех данных на диске.
SELECT relname AS relation_name,
       pg_size_pretty(pg_table_size(relid)) AS data_size,
       pg_size_pretty(pg_indexes_size(relid)) AS indexes_size,
       pg_size_pretty(pg_total_relation_size(relid)) AS total_size
FROM pg_stat_user_tables
WHERE schemaname = 'credit'
ORDER BY pg_total_relation_size(relid) DESC;

