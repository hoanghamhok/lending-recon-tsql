/* Các tầng dữ liệu
   raw  : đúng những gì có trong file, mọi cột là chuỗi, chỉ giữ dữ liệu của ngày đang nạp
   core : dữ liệu đã kiểm tra, đúng kiểu, có khoá
   rec  : kết quả đối soát
   mart : bảng và view cho báo cáo
   etl  : nhật ký chạy, dòng bị loại */
CREATE SCHEMA raw;
GO
CREATE SCHEMA core;
GO
CREATE SCHEMA rec;
GO
CREATE SCHEMA mart;
GO
CREATE SCHEMA etl;
GO

/* ---------- etl ---------- */
CREATE TABLE etl.batch (
    batch_id       int IDENTITY PRIMARY KEY,
    business_date  date          NOT NULL,
    started_at     datetime2(3)  NOT NULL DEFAULT SYSDATETIME(),
    finished_at    datetime2(3)  NULL,
    status         varchar(10)   NOT NULL DEFAULT 'RUNNING' CHECK (status IN ('RUNNING','SUCCESS','FAILED')),
    error_message  nvarchar(2000) NULL
);
CREATE INDEX ix_batch_date ON etl.batch (business_date, status);

CREATE TABLE etl.step_log (
    step_id     int IDENTITY PRIMARY KEY,
    batch_id    int           NOT NULL REFERENCES etl.batch,
    step_name   varchar(60)   NOT NULL,
    row_count   int           NULL,
    duration_ms int           NOT NULL,
    logged_at   datetime2(3)  NOT NULL DEFAULT SYSDATETIME()
);

CREATE TABLE etl.reject (
    reject_id     int IDENTITY PRIMARY KEY,
    business_date date           NOT NULL,
    source_name   varchar(30)    NOT NULL,
    line_no       int            NOT NULL,
    reason        varchar(60)    NOT NULL,
    row_text      nvarchar(1000) NOT NULL
);
CREATE INDEX ix_reject_date ON etl.reject (business_date, source_name);
GO

/* ---------- raw: line_no do SQL Server đánh số, view che cột đó đi để BULK INSERT khớp với file ---------- */
CREATE TABLE raw.branch      (line_no int IDENTITY, branch_code nvarchar(200), province_code nvarchar(200));
CREATE TABLE raw.loan        (line_no int IDENTITY, contract_code nvarchar(200), customer_code nvarchar(200), branch_code nvarchar(200), product_code nvarchar(200), principal nvarchar(200), monthly_rate nvarchar(200), monthly_fee_rate nvarchar(200), term_months nvarchar(200), disbursed_on nvarchar(200));
CREATE TABLE raw.installment (line_no int IDENTITY, contract_code nvarchar(200), installment_no nvarchar(200), due_date nvarchar(200), principal_due nvarchar(200), interest_due nvarchar(200), fee_due nvarchar(200));
CREATE TABLE raw.payment     (line_no int IDENTITY, payment_code nvarchar(200), contract_code nvarchar(200), channel nvarchar(200), amount nvarchar(200), paid_at nvarchar(200), status nvarchar(200), updated_at nvarchar(200));
CREATE TABLE raw.gateway_txn (line_no int IDENTITY, gateway_ref nvarchar(200), partner nvarchar(200), order_ref nvarchar(200), contract_code nvarchar(200), amount nvarchar(200), txn_at nvarchar(200), settle_date nvarchar(200), status nvarchar(200));
CREATE TABLE raw.gl_entry    (line_no int IDENTITY, voucher_no nvarchar(200), voucher_line nvarchar(200), posting_date nvarchar(200), account_code nvarchar(200), ref_no nvarchar(200), debit nvarchar(200), credit nvarchar(200));
GO
CREATE VIEW raw.v_branch      AS SELECT branch_code, province_code FROM raw.branch;
GO
CREATE VIEW raw.v_loan        AS SELECT contract_code, customer_code, branch_code, product_code, principal, monthly_rate, monthly_fee_rate, term_months, disbursed_on FROM raw.loan;
GO
CREATE VIEW raw.v_installment AS SELECT contract_code, installment_no, due_date, principal_due, interest_due, fee_due FROM raw.installment;
GO
CREATE VIEW raw.v_payment     AS SELECT payment_code, contract_code, channel, amount, paid_at, status, updated_at FROM raw.payment;
GO
CREATE VIEW raw.v_gateway_txn AS SELECT gateway_ref, partner, order_ref, contract_code, amount, txn_at, settle_date, status FROM raw.gateway_txn;
GO
CREATE VIEW raw.v_gl_entry    AS SELECT voucher_no, voucher_line, posting_date, account_code, ref_no, debit, credit FROM raw.gl_entry;
GO

/* ---------- core ---------- */
CREATE TABLE core.province (
    province_code char(3)      NOT NULL PRIMARY KEY,
    province_name nvarchar(50) NOT NULL,
    region        nvarchar(20) NOT NULL
);
INSERT core.province VALUES
('HNI', N'Hà Nội', N'Miền Bắc'), ('HPG', N'Hải Phòng', N'Miền Bắc'), ('BNH', N'Bắc Ninh', N'Miền Bắc'),
('THA', N'Thanh Hoá', N'Miền Trung'), ('NAN', N'Nghệ An', N'Miền Trung'), ('DNG', N'Đà Nẵng', N'Miền Trung'),
('HCM', N'TP. Hồ Chí Minh', N'Miền Nam'), ('DNI', N'Đồng Nai', N'Miền Nam'), ('CTO', N'Cần Thơ', N'Miền Nam');

CREATE TABLE core.product (
    product_code varchar(10)  NOT NULL PRIMARY KEY,
    product_name nvarchar(60) NOT NULL
);
INSERT core.product VALUES ('DKXM', N'Đăng ký xe máy'), ('DKOTO', N'Đăng ký ô tô'), ('DIENTU', N'Thiết bị điện tử');

CREATE TABLE core.branch (
    branch_code   varchar(10) NOT NULL PRIMARY KEY,
    province_code char(3)     NOT NULL REFERENCES core.province
);

CREATE TABLE core.loan (
    contract_code    varchar(16)   NOT NULL PRIMARY KEY,
    customer_code    varchar(16)   NOT NULL,
    branch_code      varchar(10)   NOT NULL REFERENCES core.branch,
    product_code     varchar(10)   NOT NULL REFERENCES core.product,
    principal        decimal(18,0) NOT NULL CHECK (principal > 0),
    monthly_rate     decimal(7,5)  NOT NULL,
    monthly_fee_rate decimal(7,5)  NOT NULL,
    term_months      tinyint       NOT NULL,
    disbursed_on     date          NOT NULL
);

/* Lịch trả nợ, mỗi kỳ tách thành phí, lãi, gốc. due_from và due_to là vị trí của khoản phải thu
   trên trục luỹ kế của hợp đồng: đã thu X đồng thì mọi khoản có due_to <= X là đã trả đủ. */
CREATE TABLE core.due_component (
    contract_code  varchar(16)   NOT NULL REFERENCES core.loan,
    seq            smallint      NOT NULL,
    installment_no tinyint       NOT NULL,
    component      varchar(9)    NOT NULL CHECK (component IN ('FEE','INTEREST','PRINCIPAL')),
    due_date       date          NOT NULL,
    amount         decimal(18,0) NOT NULL CHECK (amount > 0),
    due_from       decimal(18,0) NOT NULL,
    due_to         decimal(18,0) NOT NULL,
    CONSTRAINT pk_due_component PRIMARY KEY (contract_code, seq)
);

CREATE TABLE core.payment (
    payment_code  varchar(20)   NOT NULL PRIMARY KEY,
    contract_code varchar(16)   NOT NULL REFERENCES core.loan,
    channel       varchar(10)   NOT NULL,
    amount        decimal(18,0) NOT NULL CHECK (amount > 0),
    paid_at       datetime2(0)  NOT NULL,
    status        varchar(10)   NOT NULL CHECK (status IN ('POSTED','REVERSED')),
    updated_at    datetime2(0)  NOT NULL,
    source_date   date          NOT NULL
);
CREATE INDEX ix_payment_contract ON core.payment (contract_code, paid_at) INCLUDE (amount, status);
CREATE INDEX ix_payment_source   ON core.payment (source_date) INCLUDE (contract_code);

CREATE TABLE core.gateway_txn (
    gateway_ref   varchar(24)   NOT NULL PRIMARY KEY,
    partner       varchar(10)   NOT NULL,
    order_ref     varchar(20)   NULL,          -- mã phiếu thu bên hệ thống cho vay, có khi thiếu hoặc hỏng
    contract_code varchar(16)   NOT NULL,
    amount        decimal(18,0) NOT NULL CHECK (amount > 0),
    txn_at        datetime2(0)  NOT NULL,
    settle_date   date          NOT NULL,
    status        varchar(10)   NOT NULL CHECK (status IN ('SUCCESS','REFUNDED')),
    source_date   date          NOT NULL
);

CREATE TABLE core.gl_entry (
    voucher_no   varchar(24)   NOT NULL,
    voucher_line tinyint       NOT NULL,
    posting_date date          NOT NULL,
    account_code varchar(10)   NOT NULL,
    ref_no       varchar(20)   NOT NULL,
    debit        decimal(18,0) NOT NULL,
    credit       decimal(18,0) NOT NULL,
    source_date  date          NOT NULL,
    CONSTRAINT pk_gl_entry PRIMARY KEY (voucher_no, voucher_line),
    CONSTRAINT ck_gl_one_side CHECK ((debit = 0 AND credit > 0) OR (credit = 0 AND debit > 0))
);
CREATE INDEX ix_gl_ref ON core.gl_entry (account_code, ref_no) INCLUDE (posting_date, debit, credit);

CREATE TABLE core.payment_allocation (
    payment_code   varchar(20)   NOT NULL,
    contract_code  varchar(16)   NOT NULL,
    seq            smallint      NOT NULL,
    installment_no tinyint       NOT NULL,
    component      varchar(9)    NOT NULL,
    amount         decimal(18,0) NOT NULL CHECK (amount > 0),
    CONSTRAINT pk_payment_allocation PRIMARY KEY (contract_code, payment_code, seq)
);
GO

/* ---------- rec ---------- */
CREATE TABLE rec.break_type (
    break_type  varchar(20)   NOT NULL PRIMARY KEY,
    side        char(2)       NOT NULL CHECK (side IN ('GW','GL')),
    severity    tinyint       NOT NULL,         -- 1 cao, 3 thấp
    description nvarchar(200) NOT NULL
);
INSERT rec.break_type VALUES
('MISSING_IN_GW', 'GW', 1, N'Đã ghi thu cho khách nhưng cổng thanh toán không có tiền'),
('MISSING_IN_LMS','GW', 1, N'Cổng đã nhận tiền nhưng chưa ghi thu cho khách'),
('AMOUNT_DIFF_GW','GW', 1, N'Số tiền ở cổng khác số đã ghi thu'),
('DUPLICATE_GW',  'GW', 1, N'Khách bị trừ tiền nhiều lần cho một phiếu thu'),
('STATUS_DIFF_GW','GW', 2, N'Một bên đã huỷ hoặc hoàn tiền, bên kia thì chưa'),
('REF_BROKEN_GW', 'GW', 3, N'Mã tham chiếu hỏng, đã ghép theo hợp đồng, số tiền và thời gian; cần người xác nhận'),
('MISSING_IN_GL', 'GL', 1, N'Phiếu thu chưa được hạch toán'),
('ORPHAN_GL',     'GL', 1, N'Bút toán tham chiếu tới phiếu thu không tồn tại'),
('AMOUNT_DIFF_GL','GL', 1, N'Số tiền hạch toán khác phiếu thu'),
('DUPLICATE_GL',  'GL', 1, N'Một phiếu thu bị hạch toán nhiều lần'),
('WRONG_PERIOD_GL','GL',2, N'Hạch toán sang tháng khác tháng thu tiền'),
('UNBALANCED_GL', 'GL', 1, N'Chứng từ có tổng nợ khác tổng có');

CREATE TABLE rec.break_item (
    break_id      int IDENTITY PRIMARY KEY,
    break_type    varchar(20)   NOT NULL REFERENCES rec.break_type,
    ref_key       varchar(24)   NOT NULL,       -- mã phiếu thu, mã giao dịch cổng hoặc số chứng từ
    payment_code  varchar(20)   NULL,
    contract_code varchar(16)   NULL,
    event_date    date          NOT NULL,
    lms_amount    decimal(18,0) NOT NULL,
    other_amount  decimal(18,0) NOT NULL,
    diff_amount   AS (lms_amount - other_amount) PERSISTED,
    status        varchar(13)   NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','AUTO_RESOLVED','CLOSED')),
    first_seen    date          NOT NULL,
    last_seen     date          NOT NULL,
    resolved_on   date          NULL,
    closed_by     nvarchar(100) NULL,
    note          nvarchar(500) NULL,
    CONSTRAINT uq_break UNIQUE (break_type, ref_key)
);
CREATE INDEX ix_break_open ON rec.break_item (first_seen) INCLUDE (break_type, lms_amount, other_amount) WHERE status = 'OPEN';

/* unexplained_amount phải luôn bằng 0: chênh lệch tổng của hai bên được giải thích hết bằng các lệch chi tiết */
CREATE TABLE rec.run_summary (
    run_date           date          NOT NULL,
    side               char(2)       NOT NULL,
    lms_count          int           NOT NULL,
    lms_amount         decimal(18,0) NOT NULL,
    other_count        int           NOT NULL,
    other_amount       decimal(18,0) NOT NULL,
    pending_count      int           NOT NULL,
    pending_amount     decimal(18,0) NOT NULL,
    break_count        int           NOT NULL,
    break_amount       decimal(18,0) NOT NULL,
    unexplained_amount AS (lms_amount - other_amount - pending_amount - break_amount) PERSISTED,
    CONSTRAINT pk_run_summary PRIMARY KEY (run_date, side)
);
GO

/* ---------- mart ---------- */
CREATE TABLE mart.dim_date (
    date_key     date     NOT NULL PRIMARY KEY,
    year_no      smallint NOT NULL,
    month_no     tinyint  NOT NULL,
    month_start  date     NOT NULL,
    is_month_end bit      NOT NULL
);
INSERT mart.dim_date
SELECT d, YEAR(d), MONTH(d), DATEFROMPARTS(YEAR(d), MONTH(d), 1), IIF(d = EOMONTH(d), 1, 0)
FROM (SELECT DATEADD(day, value, CAST('2025-01-01' AS date)) AS d FROM GENERATE_SERIES(0, 1094)) s;

CREATE TABLE mart.fact_payment (
    payment_code       varchar(20)   NOT NULL PRIMARY KEY,
    contract_code      varchar(16)   NOT NULL,
    paid_date          date          NOT NULL,
    channel            varchar(10)   NOT NULL,
    amount             decimal(18,0) NOT NULL,
    fee_amount         decimal(18,0) NOT NULL,
    interest_amount    decimal(18,0) NOT NULL,
    principal_amount   decimal(18,0) NOT NULL,
    unallocated_amount AS (amount - fee_amount - interest_amount - principal_amount) PERSISTED
);
CREATE INDEX ix_fact_payment_contract ON mart.fact_payment (contract_code);
CREATE INDEX ix_fact_payment_date ON mart.fact_payment (paid_date) INCLUDE (contract_code, channel, amount, fee_amount, interest_amount, principal_amount);

CREATE TABLE mart.fact_loan_snapshot (
    snapshot_date         date          NOT NULL,
    contract_code         varchar(16)   NOT NULL,
    outstanding_principal decimal(18,0) NOT NULL,
    overdue_amount        decimal(18,0) NOT NULL,
    days_past_due         smallint      NOT NULL,
    debt_group            tinyint       NOT NULL,
    CONSTRAINT pk_loan_snapshot PRIMARY KEY (snapshot_date, contract_code) WITH (DATA_COMPRESSION = PAGE)
);
GO
