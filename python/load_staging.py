"""Загрузка исходного датасета SBAnational.csv в промежуточную таблицу stg_sba_loans.

Промежуточная (staging) таблица хранит данные «как есть»: все столбцы текстовые,
без проверок. Очистка и раскладка по нормальным таблицам — следующий шаг (seed.sql).

Запуск из корня проекта:
    .venv\\Scripts\\python python\\load_staging.py
"""
import os
import time
from pathlib import Path

import psycopg

CSV_PATH = Path(__file__).resolve().parent.parent / "data" / "raw" / "SBAnational.csv"
CONN = os.environ.get(
    "CREDIT_DB",
    "host=localhost port=5433 dbname=credit_db user=postgres password=postgres",
)

# Столбцы в том же порядке, что и в CSV, имена приведены к нижнему регистру
COLUMNS = [
    "loannr_chkdgt", "name", "city", "state", "zip", "bank", "bankstate", "naics",
    "approvaldate", "approvalfy", "term", "noemp", "newexist", "createjob",
    "retainedjob", "franchisecode", "urbanrural", "revlinecr", "lowdoc", "chgoffdate",
    "disbursementdate", "disbursementgross", "balancegross", "mis_status",
    "chgoffpringr", "grappv", "sba_appv",
]


def main():
    columns_sql = ",\n    ".join(f"{c} TEXT" for c in COLUMNS)
    started = time.perf_counter()

    with psycopg.connect(CONN) as conn:
        with conn.cursor() as cur:
            cur.execute("DROP TABLE IF EXISTS stg_sba_loans")
            cur.execute(f"CREATE TABLE stg_sba_loans (\n    {columns_sql}\n)")

            # COPY — самый быстрый способ загрузить много строк: файл передаётся
            # потоком, база разбирает CSV сама, без отдельного INSERT на каждую строку
            with CSV_PATH.open("rb") as f:
                with cur.copy("COPY stg_sba_loans FROM STDIN WITH (FORMAT csv, HEADER true)") as copy:
                    while chunk := f.read(1024 * 1024):
                        copy.write(chunk)

            cur.execute("SELECT count(*) FROM stg_sba_loans")
            rows = cur.fetchone()[0]

    print(f"Загружено строк: {rows}, за {time.perf_counter() - started:.1f} с")


if __name__ == "__main__":
    main()
