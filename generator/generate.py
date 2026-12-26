"""Sinh dữ liệu giả lập của ba hệ thống nguồn, kèm đáp án của các lỗi được cài vào.

    python generator/generate.py --loans 30000 --out data/full

Mỗi ngày là một thư mục chứa các file CSV mà ba hệ thống gửi sang:
    history/       mọi thứ đến hết HISTORY_END
    2026-12-01/    phát sinh trong ngày 01/12, v.v.
    truth.csv      đáp án: lỗi nào được cài vào đâu. Chỉ test đọc file này, SQL không bao giờ thấy.
"""
import argparse
import calendar
import csv
import random
import shutil
import sys
from collections import defaultdict
from datetime import date, datetime, time, timedelta
from pathlib import Path

START = date(2025, 1, 1)
HISTORY_END = date(2026, 11, 30)
END = date(2026, 12, 25)
CUTOFF_HOUR = 23  # giao dịch từ 23h được cổng đối soát vào ngày hôm sau

PROVINCES = ["HNI"] * 5 + ["HCM"] * 5 + ["HPG", "BNH", "THA", "NAN", "DNG", "DNI", "CTO"]
PRODUCTS = {  # vốn tối thiểu, tối đa, các kỳ hạn
    "DKXM": (3_000_000, 40_000_000, (6, 9, 12, 18)),
    "DKOTO": (50_000_000, 500_000_000, (6, 12, 18)),
    "DIENTU": (2_000_000, 15_000_000, (3, 6)),
}
HEADERS = {
    "branch": "branch_code,province_code",
    "loan": "contract_code,customer_code,branch_code,product_code,principal,monthly_rate,monthly_fee_rate,term_months,disbursed_on",
    "installment": "contract_code,installment_no,due_date,principal_due,interest_due,fee_due",
    "payment": "payment_code,contract_code,channel,amount,paid_at,status,updated_at",
    "gateway_txn": "gateway_ref,partner,order_ref,contract_code,amount,txn_at,settle_date,status",
    "gl_entry": "voucher_no,voucher_line,posting_date,account_code,ref_no,debit,credit",
}
# Xác suất cài lỗi trên mỗi khoản thu. Mỗi khoản thu dính nhiều nhất một lỗi.
GW_ERRORS = {"MISSING_IN_GW": 8e-4, "MISSING_IN_LMS": 8e-4, "AMOUNT_DIFF_GW": 6e-4,
             "DUPLICATE_GW": 8e-4, "STATUS_DIFF_GW": 5e-4, "REF_BROKEN_GW": 1.2e-3}
GL_ERRORS = {"MISSING_IN_GL": 6e-4, "ORPHAN_GL": 4e-4, "AMOUNT_DIFF_GL": 5e-4,
             "DUPLICATE_GL": 5e-4, "WRONG_PERIOD_GL": 4e-4, "UNBALANCED_GL": 3e-4}


def add_months(d: date, n: int) -> date:
    y, m = divmod(d.year * 12 + d.month - 1 + n, 12)
    return date(y, m + 1, min(d.day, calendar.monthrange(y, m + 1)[1]))


class Company:
    def __init__(self, loans: int, seed: int, error_scale: float):
        self.rng = random.Random(seed)
        self.loans = loans
        self.error_scale = error_scale
        self.files = defaultdict(lambda: defaultdict(list))  # ngày -> nguồn -> các dòng
        self.truth = []
        self.seq = 0

    def emit(self, day: date, source: str, row: tuple):
        if day <= END:
            self.files[max(day, HISTORY_END)][source].append(row)

    def build(self):
        rng = self.rng
        branches = []
        for i in range(1, 61):
            code = f"PGD{i:03d}"
            branches.append(code)
            self.emit(START, "branch", (code, rng.choice(PROVINCES)))
        span = (END - START).days
        for n in range(1, self.loans + 1):
            self.loan(n, rng.choice(branches), START + timedelta(days=rng.randint(0, span)))
        self.garbage()

    def loan(self, n: int, branch: str, opened: date):
        rng = self.rng
        product = rng.choices(list(PRODUCTS), (70, 12, 18))[0]
        low, high, terms = PRODUCTS[product]
        principal = round(low + (high - low) * rng.random() ** 2.2, -5)
        principal = int(principal)
        term, rate, fee_rate = rng.choice(terms), rng.choice((0.011, 0.015, 0.016)), rng.choice((0.01, 0.02, 0.03))
        contract = f"HD{n:08d}"
        self.emit(opened, "loan", (contract, f"KH{rng.randint(1, max(2, int(self.loans * .8))):08d}", branch, product,
                                   principal, rate, fee_rate, term, opened))
        dues, left = [], principal
        for k in range(1, term + 1):
            part = principal // term if k < term else left
            interest, fee = round(left * rate), round(principal * fee_rate)
            due = add_months(opened, k)
            self.emit(opened, "installment", (contract, k, due, part, interest, fee))
            dues.append((due, part + interest + fee))
            left -= part
        self.behave(contract, dues)

    def behave(self, contract: str, dues: list):
        """Khách trả nợ ra sao: đúng hạn, hay trễ, hoặc bỏ hẳn từ một kỳ nào đó."""
        rng = self.rng
        kind = rng.choices(("good", "slow", "bad"), (84, 10, 6))[0]
        stop = rng.randint(1, len(dues)) if kind == "bad" else None
        last_day = START
        k = 0
        while k < len(dues):
            due, amount = dues[k]
            if stop and k + 1 >= stop:
                return
            if kind == "good" and k + 1 < len(dues) and rng.random() < 0.03:  # trả trước một kỳ
                amount += dues[k + 1][1]
                k += 1
            delay = rng.randint(8, 65) if kind == "slow" and rng.random() < 0.6 else rng.randint(-4, 3)
            day = max(due + timedelta(days=delay), last_day)
            last_day = day
            if k == len(dues) - 1 and rng.random() < 0.05:  # kỳ cuối trả dư cho tròn tiền
                amount += 1000 - amount % 1000
            hour = rng.choices((rng.randint(8, 20), rng.randint(21, 22), 23), (92, 5, 3))[0]
            at = datetime.combine(day, time(hour, rng.randint(0, 59), rng.randint(0, 59)))
            if rng.random() < 0.02 and amount % 2 == 0:  # hai lần trả bằng nhau, cách vài phút: hợp lệ, không phải trùng
                self.payment(contract, amount // 2, at)
                self.payment(contract, amount // 2, min(at + timedelta(minutes=rng.randint(2, 9)),
                                                        datetime.combine(day, time(23, 59, 59))))
            else:
                self.payment(contract, amount, at)
            k += 1

    def pick_error(self, cash: bool, day: date):
        errors = dict(GL_ERRORS) if cash else {**GW_ERRORS, **GL_ERRORS}
        roll = self.rng.random()
        for name, p in errors.items():
            roll -= p * self.error_scale
            if roll < 0:
                return name
        return None

    def payment(self, contract: str, amount: int, at: datetime):
        rng, day = self.rng, at.date()
        if day > END:
            return
        self.seq += 1
        code = f"PT{day:%y%m%d}{self.seq:07d}"
        cash = rng.random() < 0.35
        channel = "CASH" if cash else rng.choice(("QR", "WALLET", "CARD"))
        error = self.pick_error(cash, day)

        def truth(kind, ref, resolved=None, late=None):
            self.truth.append((kind, ref, code, day, late or day, resolved or ""))

        # --- hệ thống cho vay
        if error != "MISSING_IN_LMS":
            self.emit(day, "payment", (code, contract, channel, amount, at, "POSTED", at))
        # --- cổng thanh toán
        settle = day + timedelta(days=1) if at.hour >= CUTOFF_HOUR else day
        gw_ref = f"GW{self.seq:010d}"
        if not cash:
            txn_at = at + timedelta(seconds=rng.randint(-40, 40))
            settle = max(settle, txn_at.date())
            partner = {"QR": "NAPAS", "WALLET": "VIDIENTU", "CARD": "THE"}[channel]
            gw_amount, order_ref, gw_status = amount, code, "SUCCESS"
            if error == "AMOUNT_DIFF_GW":
                gw_amount = max(1000, amount + rng.choice((-1, 1)) * rng.choice((1000, 9000, 50_000)))
                truth(error, code, late=settle)
            elif error == "REF_BROKEN_GW":
                order_ref = rng.choice(("", code[:-2], "X" + code[1:]))
                truth(error, gw_ref, late=settle)
            elif error == "MISSING_IN_LMS":
                truth(error, gw_ref, late=settle)
            elif error == "MISSING_IN_GW":
                truth(error, code, late=settle)
            elif error == "STATUS_DIFF_GW":
                gw_status = "REFUNDED"
                truth(error, code, late=settle)
            if error != "MISSING_IN_GW":
                self.emit(settle, "gateway_txn", (gw_ref, partner, order_ref, contract, gw_amount, txn_at, settle, gw_status))
            if error == "DUPLICATE_GW":
                self.emit(settle, "gateway_txn", ("GX" + gw_ref[2:], partner, code, contract, amount,
                                                  txn_at + timedelta(seconds=rng.randint(3, 20)), settle, "SUCCESS"))
                truth(error, "GX" + gw_ref[2:], late=settle)
        # --- sổ kế toán. Phiếu thu không có trong hệ thống cho vay thì kế toán cũng không biết.
        if error == "MISSING_IN_LMS":
            return
        gl_day, gl_amount, ref, posting = day, amount, code, day
        if error == "MISSING_IN_GL":
            if rng.random() < 0.5:  # kế toán ghi bù sau vài ngày: lệch phải tự đóng
                gl_day = day + timedelta(days=rng.randint(1, 3))
                truth(error, code, resolved=gl_day)
            else:
                truth(error, code)
                return
        elif error == "AMOUNT_DIFF_GL":
            gl_amount = amount + 9 * rng.choice((1000, 10_000, 100_000))
            truth(error, code)
        elif error == "WRONG_PERIOD_GL":
            posting = add_months(day.replace(day=1), 1)
            truth(error, code)
        elif error == "ORPHAN_GL":
            truth(error, f"CT{self.seq:09d}O")
            self.voucher(day, f"CT{self.seq:09d}O", posting, f"PT9{self.seq:08d}", gl_amount, cash)
        elif error == "UNBALANCED_GL":
            truth(error, f"CT{self.seq:09d}")
        self.voucher(gl_day, f"CT{self.seq:09d}", posting, ref, gl_amount, cash,
                     skew=1000 if error == "UNBALANCED_GL" else 0)
        if error == "DUPLICATE_GL":
            self.voucher(day, f"CT{self.seq:09d}D", posting, code, amount, cash)
            truth(error, code)
        # --- huỷ phiếu hợp lệ: cả ba bên cùng huỷ trong một ngày, không phải lệch
        if error is None and rng.random() < 0.003:
            off = settle + timedelta(days=rng.randint(0, 3))
            if off <= END:
                self.emit(off, "payment", (code, contract, channel, amount, at, "REVERSED",
                                           datetime.combine(off, time(23, 50))))
                if not cash:
                    self.emit(off, "gateway_txn", (gw_ref, partner, code, contract, amount, txn_at, settle, "REFUNDED"))
                self.voucher(off, f"CT{self.seq:09d}R", off, code, amount, cash, reverse=True)

    def voucher(self, day, no, posting, ref, amount, cash, skew=0, reverse=False):
        money, loan = "1111" if cash else "1388", "131"
        debit, credit = (loan, money) if reverse else (money, loan)
        first, second = (amount, amount + skew) if reverse else (amount + skew, amount)
        self.emit(day, "gl_entry", (no, 1, posting, debit, ref, first, 0))
        self.emit(day, "gl_entry", (no, 2, posting, credit, ref, 0, second))

    def garbage(self):
        """Dòng hỏng trong file: phải bị loại kèm lý do, không được làm hỏng cả ngày nạp."""
        for day, sources in self.files.items():
            rows = sources.get("payment")
            if not rows:
                continue
            code, contract, channel, amount, at, status, upd = self.rng.choice(rows)
            rows += [
                (f"PTBAD{day:%y%m%d}1", contract, channel, "12x000", at, status, upd),
                (f"PTBAD{day:%y%m%d}2", contract, channel, -amount, at, status, upd),
                (f"PTBAD{day:%y%m%d}3", contract, channel, amount, f"{day:%Y}-13-45 10:00:00", status, upd),
                (f"PTBAD{day:%y%m%d}4", "HD99999999", channel, amount, at, status, upd),
                (code, contract, channel, amount, at, status, upd),  # một dòng bị gửi lặp
            ]

    def write(self, out: Path):
        if out.exists():
            shutil.rmtree(out)
        for i in range((END - HISTORY_END).days + 1):
            day = HISTORY_END + timedelta(days=i)
            folder = out / ("history" if day == HISTORY_END else day.isoformat())
            folder.mkdir(parents=True)
            for source, header in HEADERS.items():
                with open(folder / f"{source}.csv", "w", newline="", encoding="ascii") as f:
                    f.write(header + "\n")
                    csv.writer(f, lineterminator="\n").writerows(self.files[day][source])
        with open(out / "truth.csv", "w", newline="", encoding="ascii") as f:
            f.write("break_type,ref_key,payment_code,event_date,visible_from,resolved_on\n")
            csv.writer(f, lineterminator="\n").writerows(self.truth)


def generate(out: Path, loans: int, seed: int = 88, error_scale: float = 1.0) -> Company:
    company = Company(loans, seed, error_scale)
    company.build()
    company.write(out)
    return company


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    p = argparse.ArgumentParser()
    p.add_argument("--loans", type=int, default=30_000)
    p.add_argument("--seed", type=int, default=88)
    p.add_argument("--out", type=Path, default=Path("data/full"))
    a = p.parse_args()
    c = generate(a.out, a.loans, a.seed)
    print(f"{a.loans:,} hợp đồng, {c.seq:,} khoản thu, {len(c.truth):,} lỗi được cài -> {a.out}")
