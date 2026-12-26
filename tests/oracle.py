"""Tính lại dư nợ, quá hạn và phân bổ tiền thu bằng Python, đọc thẳng từ file CSV.

Cố tình làm theo cách khác với SQL (đi từng phiếu thu, trừ dần từng khoản phải thu) và không dùng chung code,
để nếu một bên sai thì hai kết quả không thể cùng sai giống nhau.
"""
import csv
from collections import defaultdict
from datetime import date, datetime
from pathlib import Path


def rows(folder: Path, source: str):
    with open(folder / f"{source}.csv", encoding="ascii") as f:
        yield from csv.DictReader(f)


def compute(data: Path, as_of: date):
    folders = [data / "history"] + sorted(p for p in data.iterdir() if p.name[:2] == "20" and p.name <= as_of.isoformat())
    owed, payments, known = defaultdict(list), {}, set()
    for folder in folders:
        known |= {r["contract_code"] for r in rows(folder, "loan")}
        for r in rows(folder, "installment"):
            for part in ("fee_due", "interest_due", "principal_due"):
                if int(r[part]):
                    owed[r["contract_code"]].append([date.fromisoformat(r["due_date"]), part, int(r[part])])
        for r in rows(folder, "payment"):
            if r["payment_code"].startswith("PTBAD"):
                continue
            old = payments.get(r["payment_code"])
            if old is None or r["updated_at"] >= old["updated_at"]:
                payments[r["payment_code"]] = r

    split = {}
    for p in sorted(payments.values(), key=lambda r: (r["paid_at"], r["payment_code"])):
        if p["status"] != "POSTED" or datetime.fromisoformat(p["paid_at"]).date() > as_of:
            continue
        left, used = int(p["amount"]), {"fee_due": 0, "interest_due": 0, "principal_due": 0}
        for item in owed[p["contract_code"]]:
            take = min(left, item[2])
            item[2] -= take
            used[item[1]] += take
            left -= take
            if not left:
                break
        split[p["payment_code"]] = (used["fee_due"], used["interest_due"], used["principal_due"], left)

    loans = {}
    for contract in known:
        items = [i for i in owed[contract] if i[2]]
        if not items:
            continue
        late = [i for i in items if i[0] < as_of]
        days = (as_of - min(i[0] for i in late)).days if late else 0
        group = 1 if days < 10 else 2 if days <= 90 else 3 if days <= 180 else 4 if days <= 360 else 5
        loans[contract] = (sum(i[2] for i in items if i[1] == "principal_due"), sum(i[2] for i in late), days, group)
    return loans, split
