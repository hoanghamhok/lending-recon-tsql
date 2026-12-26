"""Đo ba ca tối ưu trên bản sao phóng to của bảng phiếu thu. Cần chạy "python run.py all" trước.

    python tuning/run_tuning.py

Mỗi ca chạy câu chậm rồi câu nhanh, kiểm tra hai câu cho cùng kết quả, và lấy số đo từ sys.dm_exec_query_stats.
Execution plan được lưu vào tuning/plans/*.sqlplan, mở được bằng SSMS.
"""
import re
import statistics
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import db  # noqa: E402

HERE = Path(__file__).resolve().parent
RUNS = 3


def measure(conn, name: str, sql: str):
    """Chạy vài lần khi dữ liệu đã nằm trong bộ nhớ, trả về kết quả, số trang đọc, CPU, thời gian và các phép duyệt bảng."""
    tagged = f"/* tuning:{name} */ {sql}"
    result = db.query(conn, tagged)
    cpu, elapsed = [], []
    for _ in range(RUNS):
        assert db.query(conn, tagged) == result
        reads, c, e, plan = db.query(conn, f"""
            SELECT TOP 1 s.last_logical_reads, s.last_worker_time / 1000.0, s.last_elapsed_time / 1000.0, CONVERT(nvarchar(max), p.query_plan)
            FROM sys.dm_exec_query_stats s CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) t CROSS APPLY sys.dm_exec_query_plan(s.plan_handle) p
            WHERE t.text LIKE '%/* tuning:{name} */%' AND t.text NOT LIKE '%dm_exec_query_stats%' AND s.last_logical_reads > 0 ORDER BY s.last_execution_time DESC""")[0]
        cpu.append(float(c))
        elapsed.append(float(e))
    (HERE / "plans").mkdir(exist_ok=True)
    (HERE / "plans" / f"{name}.sqlplan").write_text(plan, encoding="utf-8")
    access = sorted(set(re.findall(r'PhysicalOp="((?:Clustered |Columnstore )?Index (?:Scan|Seek)|Table Scan)"', plan)))
    return result, reads, statistics.median(cpu), statistics.median(elapsed), access


def main():
    with db.connect() as conn:
        cur = conn.cursor()
        cur.execute((HERE / "setup.sql").read_text(encoding="utf-8"))
        print(f"lab.payment: {db.query(conn, 'SELECT COUNT(*) FROM lab.payment')[0][0]:,} dòng\n")
        print(f"{'':30}{'trang đọc':>12}{'CPU ms':>10}{'tổng ms':>10}  cách đọc bảng")
        for folder in sorted(p for p in HERE.iterdir() if p.is_dir() and p.name[0].isdigit()):
            before = measure(conn, folder.name + "_before", (folder / "before.sql").read_text(encoding="utf-8"))
            if (folder / "index.sql").exists():
                cur.execute((folder / "index.sql").read_text(encoding="utf-8"))
            after = measure(conn, folder.name + "_after", (folder / "after.sql").read_text(encoding="utf-8"))
            assert before[0] == after[0], f"{folder.name}: hai câu cho kết quả khác nhau"
            for label, m in (("trước", before), ("sau", after)):
                print(f"{folder.name + ' ' + label:30}{m[1]:>12,}{m[2]:>10,.1f}{m[3]:>10,.1f}  {', '.join(m[4])}")
            print(f"{'':30}{before[1] / max(after[1], 1):>11,.0f}x{before[2] / max(after[2], 0.01):>9,.0f}x{before[3] / max(after[3], 0.01):>9,.0f}x\n")


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    main()
