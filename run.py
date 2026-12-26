"""Điều khiển project.

    python run.py up        bật SQL Server trong Docker
    python run.py all       sinh dữ liệu, dựng database, chạy lịch sử và 25 ngày của tháng 12/2026
    python run.py day 2026-12-25    chạy lại một ngày
    python run.py report    in kết quả đối soát
    python run.py stop      tắt SQL Server
"""
import argparse
import subprocess
import sys
import time

import db
from generator.generate import END, HISTORY_END, generate


def up():
    db.password()
    subprocess.run(["docker", "compose", "up", "-d"], cwd=db.ROOT, check=True)
    if db.wait_until_ready():
        return print("SQL Server đã sẵn sàng ở 127.0.0.1:14333")
    sys.exit("SQL Server chưa trả lời sau 60 giây, xem: docker logs lending-sqlserver")


def stop():
    """Container bỏ qua tín hiệu tắt của Docker và sẽ bị ngắt cứng, nên ra lệnh tắt từ bên trong để dữ liệu được ghi hết xuống đĩa."""
    try:
        with db.connect("master") as conn:
            conn.cursor().execute("SHUTDOWN")
    except Exception:
        pass   # kết nối bị cắt là đúng: server đang tắt
    for _ in range(60):
        state = subprocess.run(["docker", "inspect", "-f", "{{.State.Running}} {{.State.ExitCode}}", "lending-sqlserver"],
                               capture_output=True, text=True).stdout.split()
        if not state or state[0] == "false":
            return print("Đã tắt SQL Server")
        time.sleep(1)
    sys.exit("SQL Server chưa tắt sau 60 giây, xem: docker logs lending-sqlserver")


def load(database: str, name: str, quiet=False):
    """Nạp lịch sử rồi từng ngày trong data/<name>."""
    days = sorted(p.name for p in (db.ROOT / "data" / name).glob("20??-??-??"))
    with db.connect(database) as conn:
        step(conn, HISTORY_END.isoformat(), f"/data/{name}/history", True, quiet)
        for day in days:
            step(conn, day, f"/data/{name}/{day}", False, quiet)


def step(conn, day, path, history, quiet):
    t = time.perf_counter()
    db.run_day(conn, day, path, history)
    if not quiet:
        print(f"{day}  {time.perf_counter() - t:5.1f}s")


def report(database="lending"):
    with db.connect(database) as conn:
        print("\nTổng kiểm soát ngày gần nhất")
        for r in db.query(conn, """SELECT side, lms_count, other_count, lms_amount - other_amount, pending_amount, break_amount, unexplained_amount
                                   FROM rec.run_summary WHERE run_date = (SELECT MAX(run_date) FROM rec.run_summary)"""):
            print(f"  {r[0]}: {r[1]:,} so với {r[2]:,} dòng; chênh {r[3]:,} đ = chờ {r[4]:,} + lệch {r[5]:,}; chưa giải thích {r[6]:,}")
        print("\nLệch theo loại (đang mở / đã tự đóng)")
        for r in db.query(conn, """SELECT break_type, SUM(IIF(status='OPEN',1,0)), SUM(IIF(status='AUTO_RESOLVED',1,0))
                                   FROM rec.break_item GROUP BY break_type ORDER BY 1"""):
            print(f"  {r[0]:16} {r[1]:5} / {r[2]}")


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command", choices=["up", "all", "day", "report", "stop"])
    p.add_argument("date", nargs="?")
    p.add_argument("--loans", type=int, default=30_000)
    a = p.parse_args()
    if a.command == "up":
        up()
    elif a.command == "stop":
        stop()
    elif a.command == "all":
        c = generate(db.ROOT / "data/full", a.loans)
        print(f"Đã sinh {a.loans:,} hợp đồng, {c.seq:,} khoản thu, {len(c.truth):,} lỗi được cài")
        db.deploy("lending")
        load("lending", "full")
        report()
    elif a.command == "day":
        if not a.date or not HISTORY_END.isoformat() < a.date <= END.isoformat():
            p.error("cần ngày từ 2026-12-01 đến 2026-12-25")
        with db.connect() as conn:
            db.run_day(conn, a.date, f"/data/full/{a.date}")
        report()
    else:
        report()
