"""Kết nối SQL Server và triển khai các file trong sql/."""
import os
import re
import time
import secrets
from pathlib import Path

import pymssql

ROOT = Path(__file__).resolve().parent
ENV = ROOT / ".env"


def password() -> str:
    if os.environ.get("MSSQL_SA_PASSWORD"):
        return os.environ["MSSQL_SA_PASSWORD"]
    if not ENV.exists():
        ENV.write_text(f"MSSQL_SA_PASSWORD=Aa1-{secrets.token_urlsafe(16)}\n", encoding="ascii")
    return ENV.read_text(encoding="ascii").split("MSSQL_SA_PASSWORD=", 1)[1].split()[0]


def connect(database: str = "lending", as_dict: bool = False):
    return pymssql.connect(server="127.0.0.1", port=14333, user="sa", password=password(), database=database,
                           autocommit=True, as_dict=as_dict, login_timeout=5, charset="UTF-8")


def query(conn, sql: str, params=None) -> list:
    cur = conn.cursor()
    cur.execute(sql, params)
    return cur.fetchall()


def wait_until_ready(seconds: int = 60) -> bool:
    """Server nhận kết nối trước khi khôi phục xong các database. Xoá một database đúng lúc đó thì
    file của nó bị bỏ lại và lần tạo sau báo lỗi 5170, nên phải chờ mọi database mở xong."""
    end = time.time() + seconds
    while time.time() < end:
        try:
            with connect("master") as conn:
                if not query(conn, "SELECT name FROM sys.databases WHERE state <> 0 OR ISNULL(HAS_DBACCESS(name), 0) = 0"):
                    return True
        except pymssql.Error:
            pass
        time.sleep(0.5)
    return False


def deploy(database: str) -> None:
    """Dựng lại database từ đầu."""
    wait_until_ready()
    with connect("master") as conn:
        cur = conn.cursor()
        cur.execute(f"""IF DB_ID('{database}') IS NOT NULL
            BEGIN ALTER DATABASE [{database}] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [{database}]; END""")
        # Collation tiếng Việt, lưu UTF-8. RCSI để người xem báo cáo không bị chặn khi đang nạp
        cur.execute(f"CREATE DATABASE [{database}] COLLATE Vietnamese_100_CI_AS_SC_UTF8")
        cur.execute(f"ALTER DATABASE [{database}] SET RECOVERY SIMPLE, READ_COMMITTED_SNAPSHOT ON")
    with connect(database) as conn:
        cur = conn.cursor()
        for file in sorted((ROOT / "sql").glob("*.sql")):
            for batch in re.split(r"^GO\s*$", file.read_text(encoding="utf-8"), flags=re.M | re.I):
                if batch.strip():
                    try:
                        cur.execute(batch)
                    except pymssql.Error as e:
                        raise RuntimeError(f"{file.name}: {e}\n{batch[:300]}") from e


def run_day(conn, business_date: str, folder: str, month_end_history: bool = False) -> None:
    cur = conn.cursor()
    cur.execute("EXEC etl.usp_run_day %s, %s, %s", (business_date, folder, int(month_end_history)))
    while cur.nextset():
        pass
