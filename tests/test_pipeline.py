import csv
import shutil
from datetime import date

import db
import pymssql
import pytest
from conftest import DATA, DATABASE
from generator.generate import END, HISTORY_END

from oracle import compute

LAST = END.isoformat()


def truth():
    with open(DATA / "truth.csv", encoding="ascii") as f:
        return [r for r in csv.DictReader(f) if r["visible_from"] <= LAST]


def fingerprint(conn):
    """Dấu vết của mọi bảng kết quả, để so trước và sau khi chạy lại."""
    tables = ["core.payment", "core.gateway_txn", "core.gl_entry", "core.payment_allocation", "mart.fact_payment",
              "mart.fact_loan_snapshot", "rec.run_summary"]
    out = {t: db.query(conn, f"SELECT COUNT(*), CHECKSUM_AGG(BINARY_CHECKSUM(*)) FROM {t}")[0] for t in tables}
    out["break"] = db.query(conn, """SELECT COUNT(*), CHECKSUM_AGG(BINARY_CHECKSUM(break_type, ref_key, lms_amount, other_amount, status,
                                     first_seen, last_seen, resolved_on)) FROM rec.break_item""")[0]
    return out


# ---------- đối soát ----------

def test_finds_exactly_the_injected_errors(conn):
    """Không sót lỗi nào và không báo nhầm dòng nào."""
    expected = {(r["break_type"], r["ref_key"]) for r in truth() if not r["resolved_on"] or r["resolved_on"] > LAST}
    found = set(db.query(conn, "SELECT break_type, ref_key FROM rec.break_item WHERE status = 'OPEN'"))
    assert found - expected == set(), "báo nhầm"
    assert expected - found == set(), "bỏ sót"
    assert len({kind for kind, _ in expected}) == 12


def test_late_bookings_close_themselves(conn):
    """Kế toán ghi bù trong tháng 12: lệch phải mở đúng ngày phát sinh và tự đóng đúng ngày ghi bù."""
    expected = {(r["ref_key"], r["event_date"], r["resolved_on"]) for r in truth()
                if HISTORY_END.isoformat() < r["resolved_on"] <= LAST and r["event_date"] > HISTORY_END.isoformat()}
    found = {(k, str(a), str(b)) for k, a, b in db.query(conn, """SELECT ref_key, first_seen, resolved_on FROM rec.break_item
             WHERE status = 'AUTO_RESOLVED' AND first_seen > '2026-11-30' AND break_type = 'MISSING_IN_GL'""")}
    assert expected and found == expected


def test_control_totals_are_fully_explained(conn):
    assert db.query(conn, "SELECT COUNT(*), SUM(ABS(unexplained_amount)) FROM rec.run_summary") == [(52, 0)]


def test_late_evening_payments_wait_instead_of_alarming(conn):
    waiting = db.query(conn, "SELECT SUM(pending_count) FROM rec.run_summary WHERE side = 'GW'")[0][0]
    assert waiting > 0


# ---------- dư nợ và phân bổ, so với cách tính độc lập ----------

@pytest.mark.parametrize("as_of", [HISTORY_END, date(2026, 12, 10), END])
def test_loan_balances_match_independent_calculation(conn, as_of):
    loans, _ = compute(DATA, as_of)
    found = {r[0]: tuple(int(x) for x in r[1:]) for r in db.query(conn, """SELECT contract_code, outstanding_principal, overdue_amount,
             days_past_due, debt_group FROM mart.fact_loan_snapshot WHERE snapshot_date = %s""", (as_of.isoformat(),))}
    assert found == loans


def test_payment_split_matches_independent_calculation(conn):
    _, split = compute(DATA, END)
    found = {r[0]: tuple(int(x) for x in r[1:]) for r in db.query(
        conn, "SELECT payment_code, fee_amount, interest_amount, principal_amount, unallocated_amount FROM mart.fact_payment")}
    assert found == split


# ---------- vận hành ----------

def test_bad_rows_are_rejected_with_a_reason(conn):
    got = dict(db.query(conn, "SELECT reason, COUNT(*) FROM etl.reject WHERE business_date = %s GROUP BY reason", (LAST,)))
    assert got == {"BAD_AMOUNT": 1, "NON_POSITIVE_AMOUNT": 1, "BAD_DATE": 1, "UNKNOWN_CONTRACT": 1, "DUPLICATE_LINE": 1}


def test_rerunning_the_last_day_changes_nothing(conn):
    before = fingerprint(conn)
    db.run_day(conn, LAST, f"/data/test/{LAST}")
    assert fingerprint(conn) == before


def test_failed_day_leaves_no_trace(conn):
    """File mà gần hết dòng bị hỏng: cả ngày phải được hoàn tác và ghi lại lý do."""
    broken = DATA / "broken"
    shutil.copytree(DATA / LAST, broken, dirs_exist_ok=True)
    lines = (broken / "payment.csv").read_text().splitlines()
    (broken / "payment.csv").write_text("\n".join([lines[0]] + [f"PTX{i},HD0,QR,abc,x,POSTED,x" for i in range(200)]) + "\n")
    before = fingerprint(conn)
    with pytest.raises(pymssql.Error, match="50002"):
        db.run_day(conn, LAST, "/data/test/broken")
    with db.connect(DATABASE) as fresh:
        assert fingerprint(fresh) == before
        status, message = db.query(fresh, "SELECT TOP 1 status, error_message FROM etl.batch ORDER BY batch_id DESC")[0]
        assert status == "FAILED" and "2%" in message
        db.run_day(fresh, LAST, f"/data/test/{LAST}")  # khoá đã được nhả, chạy lại được ngay


def test_older_day_is_refused(conn):
    with pytest.raises(pymssql.Error, match="50011"):
        db.run_day(conn, "2026-12-01", "/data/test/2026-12-01")


def test_two_runs_cannot_overlap(conn):
    with db.connect(DATABASE) as other:
        db.query(other, """DECLARE @r int; EXEC @r = sp_getapplock @Resource='etl.run_day', @LockMode='Exclusive',
                           @LockOwner='Session', @LockTimeout=0; SELECT @r""")
        with pytest.raises(pymssql.Error, match="50010"):
            db.run_day(conn, LAST, f"/data/test/{LAST}")


def test_folder_name_cannot_inject_sql(conn):
    with pytest.raises(pymssql.Error, match="50001"):
        db.run_day(conn, LAST, "/data/x'; DROP TABLE core.loan --")


def test_closed_break_stays_closed(conn):
    cur = conn.cursor()
    break_id = db.query(conn, "SELECT MIN(break_id) FROM rec.break_item WHERE status = 'OPEN'")[0][0]
    with pytest.raises(pymssql.Error, match="50004"):
        cur.execute("EXEC rec.usp_close_break %s, %s, %s", (break_id, "ketoan", " "))
    cur.execute("EXEC rec.usp_close_break %s, %s, %s", (break_id, "ketoan", "Đã hoàn tiền cho khách"))
    db.run_day(conn, LAST, f"/data/test/{LAST}")
    assert db.query(conn, "SELECT status, note FROM rec.break_item WHERE break_id = %s", (break_id,)) == [("CLOSED", "Đã hoàn tiền cho khách")]
    cur.execute("UPDATE rec.break_item SET status = 'OPEN', note = NULL, closed_by = NULL, resolved_on = NULL WHERE break_id = %s", (break_id,))


def test_report_reader_sees_only_mart(conn):
    cur = conn.cursor()
    cur.execute("CREATE USER bi_test WITHOUT LOGIN; ALTER ROLE report_reader ADD MEMBER bi_test")
    try:
        cur.execute("EXECUTE AS USER = 'bi_test'; SELECT COUNT(*) FROM mart.v_break")
        assert cur.fetchone()[0] > 0
        with pytest.raises(pymssql.Error, match="229"):
            cur.execute("SELECT COUNT(*) FROM core.loan")
    finally:
        cur.execute("REVERT; DROP USER bi_test")
