-- Phòng thí nghiệm riêng, không đụng vào bảng thật. Nhân 5 lần số phiếu thu.
IF SCHEMA_ID('lab') IS NULL EXEC('CREATE SCHEMA lab');
DROP TABLE IF EXISTS lab.payment;
CREATE TABLE lab.payment (
    payment_id    int IDENTITY NOT NULL CONSTRAINT pk_lab_payment PRIMARY KEY,
    contract_code varchar(16)   NOT NULL,
    branch_code   varchar(10)   NOT NULL,
    channel       varchar(10)   NOT NULL,
    amount        decimal(18,0) NOT NULL,
    paid_at       datetime2(0)  NOT NULL,
    note          char(80)      NOT NULL DEFAULT ''   -- cho dòng dữ liệu rộng như bảng thật ngoài đời
);
INSERT lab.payment (contract_code, branch_code, channel, amount, paid_at)
SELECT p.contract_code + CHAR(65 + s.value), l.branch_code, p.channel, p.amount, p.paid_at
FROM core.payment p JOIN core.loan l ON l.contract_code = p.contract_code
CROSS JOIN GENERATE_SERIES(0, 4) s
ORDER BY p.paid_at, p.payment_code, s.value;
UPDATE STATISTICS lab.payment WITH FULLSCAN;
