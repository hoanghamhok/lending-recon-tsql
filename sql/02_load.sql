/* Nạp file của một ngày: raw -> kiểm tra -> core. Chạy lại cùng ngày cho ra cùng kết quả. */
CREATE OR ALTER PROCEDURE etl.usp_load_raw @folder varchar(200)
AS
BEGIN
    SET NOCOUNT ON;
    -- Đường dẫn không truyền được bằng tham số vào BULK INSERT nên phải ghép chuỗi, vì vậy chỉ nhận ký tự an toàn
    IF @folder LIKE '%[^a-zA-Z0-9/_-]%' OR @folder NOT LIKE '/data/%'
        THROW 50001, N'Đường dẫn không hợp lệ', 1;

    DECLARE @source sysname, @sql nvarchar(max);
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT s FROM (VALUES ('branch'),('loan'),('installment'),('payment'),('gateway_txn'),('gl_entry')) v(s);
    OPEN c;
    FETCH NEXT FROM c INTO @source;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @sql = N'TRUNCATE TABLE raw.' + QUOTENAME(@source) + N';
            BULK INSERT raw.' + QUOTENAME('v_' + @source) + N' FROM ''' + @folder + N'/' + @source + N'.csv''
            WITH (FORMAT = ''CSV'', FIRSTROW = 2, ROWTERMINATOR = ''0x0a'', KEEPNULLS, TABLOCK);';
        EXEC sys.sp_executesql @sql;
        FETCH NEXT FROM c INTO @source;
    END;
    CLOSE c; DEALLOCATE c;
END;
GO

CREATE OR ALTER PROCEDURE etl.usp_load_core @business_date date
AS
BEGIN
    SET NOCOUNT ON;
    DELETE etl.reject WHERE business_date = @business_date;

    /* ---------- chi nhánh, hợp đồng, lịch trả nợ: chỉ thêm mới ---------- */
    INSERT core.branch (branch_code, province_code)
    SELECT r.branch_code, r.province_code FROM raw.branch r
    WHERE NOT EXISTS (SELECT 1 FROM core.branch b WHERE b.branch_code = r.branch_code);

    INSERT core.loan
    SELECT r.contract_code, r.customer_code, r.branch_code, r.product_code, TRY_CONVERT(decimal(18,0), r.principal),
           TRY_CONVERT(decimal(7,5), r.monthly_rate), TRY_CONVERT(decimal(7,5), r.monthly_fee_rate),
           TRY_CONVERT(tinyint, r.term_months), TRY_CONVERT(date, r.disbursed_on, 23)
    FROM raw.loan r
    WHERE NOT EXISTS (SELECT 1 FROM core.loan l WHERE l.contract_code = r.contract_code);

    WITH component AS (
        SELECT CONVERT(varchar(16), r.contract_code) AS contract_code, CONVERT(tinyint, r.installment_no) AS installment_no,
               CONVERT(date, r.due_date, 23) AS due_date, c.component, CONVERT(decimal(18,0), c.amount) AS amount, c.priority
        FROM raw.installment r
        CROSS APPLY (VALUES (1, 'FEE', r.fee_due), (2, 'INTEREST', r.interest_due), (3, 'PRINCIPAL', r.principal_due)) c (priority, component, amount)
    )
    INSERT core.due_component (contract_code, seq, installment_no, component, due_date, amount, due_from, due_to)
    SELECT contract_code, ROW_NUMBER() OVER w, installment_no, component, due_date, amount,
           SUM(amount) OVER (w ROWS UNBOUNDED PRECEDING) - amount, SUM(amount) OVER (w ROWS UNBOUNDED PRECEDING)
    FROM component c
    WHERE amount > 0
      AND NOT EXISTS (SELECT 1 FROM core.due_component d WHERE d.contract_code = c.contract_code)
    WINDOW w AS (PARTITION BY contract_code ORDER BY installment_no, priority);

    /* ---------- phiếu thu ---------- */
    SELECT r.line_no, r.payment_code, r.contract_code, r.channel, r.status,
           TRY_CONVERT(decimal(18,0), r.amount) AS amount,
           TRY_CONVERT(datetime2(0), r.paid_at, 120) AS paid_at,
           TRY_CONVERT(datetime2(0), r.updated_at, 120) AS updated_at,
           CONCAT_WS('|', r.payment_code, r.contract_code, r.channel, r.amount, r.paid_at, r.status, r.updated_at) AS row_text,
           ROW_NUMBER() OVER (PARTITION BY r.payment_code, r.updated_at ORDER BY r.line_no) AS copy_no,
           CAST(NULL AS varchar(60)) AS reason
    INTO #payment
    FROM raw.payment r;

    UPDATE p SET reason = CASE
            WHEN p.amount IS NULL THEN 'BAD_AMOUNT'
            WHEN p.amount <= 0 THEN 'NON_POSITIVE_AMOUNT'
            WHEN p.paid_at IS NULL OR p.updated_at IS NULL THEN 'BAD_DATE'
            WHEN p.status NOT IN ('POSTED','REVERSED') THEN 'BAD_STATUS'
            WHEN l.contract_code IS NULL THEN 'UNKNOWN_CONTRACT'
            WHEN p.copy_no > 1 THEN 'DUPLICATE_LINE' END
    FROM #payment p
    LEFT JOIN core.loan l ON l.contract_code = CONVERT(varchar(16), LEFT(p.contract_code, 16));

    INSERT etl.reject (business_date, source_name, line_no, reason, row_text)
    SELECT @business_date, 'payment', line_no, reason, row_text FROM #payment WHERE reason IS NOT NULL;

    -- Một phiếu có thể xuất hiện hai lần trong file (ghi thu rồi huỷ): lấy bản mới nhất
    SELECT payment_code, contract_code, channel, amount, paid_at, status, updated_at
    INTO #payment_latest
    FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY payment_code ORDER BY updated_at DESC) AS rn
          FROM #payment WHERE reason IS NULL) x
    WHERE rn = 1;

    UPDATE t SET status = s.status, amount = s.amount, updated_at = s.updated_at, source_date = @business_date
    FROM core.payment t JOIN #payment_latest s ON s.payment_code = t.payment_code
    WHERE s.updated_at >= t.updated_at;

    INSERT core.payment (payment_code, contract_code, channel, amount, paid_at, status, updated_at, source_date)
    SELECT payment_code, contract_code, channel, amount, paid_at, status, updated_at, @business_date
    FROM #payment_latest s
    WHERE NOT EXISTS (SELECT 1 FROM core.payment t WHERE t.payment_code = s.payment_code);

    /* ---------- cổng thanh toán ---------- */
    SELECT r.line_no, r.gateway_ref, r.partner, NULLIF(r.order_ref, '') AS order_ref, r.contract_code, r.status,
           TRY_CONVERT(decimal(18,0), r.amount) AS amount, TRY_CONVERT(datetime2(0), r.txn_at, 120) AS txn_at,
           TRY_CONVERT(date, r.settle_date, 23) AS settle_date,
           ROW_NUMBER() OVER (PARTITION BY r.gateway_ref ORDER BY r.line_no DESC) AS rn
    INTO #gw
    FROM raw.gateway_txn r;

    INSERT etl.reject (business_date, source_name, line_no, reason, row_text)
    SELECT @business_date, 'gateway_txn', line_no, 'BAD_ROW', CONCAT_WS('|', gateway_ref, contract_code, amount, txn_at, status)
    FROM #gw WHERE amount IS NULL OR amount <= 0 OR txn_at IS NULL OR settle_date IS NULL OR status NOT IN ('SUCCESS','REFUNDED');

    DELETE #gw WHERE rn > 1 OR amount IS NULL OR amount <= 0 OR txn_at IS NULL OR settle_date IS NULL OR status NOT IN ('SUCCESS','REFUNDED');

    UPDATE t SET status = s.status, amount = s.amount, source_date = @business_date
    FROM core.gateway_txn t JOIN #gw s ON s.gateway_ref = t.gateway_ref;

    INSERT core.gateway_txn (gateway_ref, partner, order_ref, contract_code, amount, txn_at, settle_date, status, source_date)
    SELECT gateway_ref, partner, order_ref, contract_code, amount, txn_at, settle_date, status, @business_date
    FROM #gw s WHERE NOT EXISTS (SELECT 1 FROM core.gateway_txn t WHERE t.gateway_ref = s.gateway_ref);

    /* ---------- sổ kế toán: bút toán không bao giờ sửa, nên thay trọn phần của ngày ---------- */
    SELECT r.line_no, r.voucher_no, TRY_CONVERT(tinyint, r.voucher_line) AS voucher_line, TRY_CONVERT(date, r.posting_date, 23) AS posting_date,
           r.account_code, r.ref_no, TRY_CONVERT(decimal(18,0), r.debit) AS debit, TRY_CONVERT(decimal(18,0), r.credit) AS credit
    INTO #gl FROM raw.gl_entry r;

    INSERT etl.reject (business_date, source_name, line_no, reason, row_text)
    SELECT @business_date, 'gl_entry', line_no, 'BAD_ROW', CONCAT_WS('|', voucher_no, voucher_line, posting_date, account_code, ref_no, debit, credit)
    FROM #gl WHERE voucher_line IS NULL OR posting_date IS NULL OR debit IS NULL OR credit IS NULL;

    DELETE core.gl_entry WHERE source_date = @business_date;
    INSERT core.gl_entry (voucher_no, voucher_line, posting_date, account_code, ref_no, debit, credit, source_date)
    SELECT voucher_no, voucher_line, posting_date, account_code, ref_no, debit, credit, @business_date
    FROM #gl WHERE voucher_line IS NOT NULL AND posting_date IS NOT NULL AND debit IS NOT NULL AND credit IS NOT NULL;

    /* ---------- quá nhiều dòng hỏng thì dừng, để người vận hành xem file trước ---------- */
    DECLARE @bad int = (SELECT COUNT(*) FROM etl.reject WHERE business_date = @business_date),
            @all int = (SELECT COUNT(*) FROM raw.payment) + (SELECT COUNT(*) FROM raw.gateway_txn) + (SELECT COUNT(*) FROM raw.gl_entry);
    IF @bad > 20 AND @bad > @all * 0.02
        THROW 50002, N'Quá 2%% số dòng bị loại, dừng nạp', 1;
END;
GO
