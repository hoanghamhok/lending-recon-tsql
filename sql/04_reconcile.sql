/* Đối soát ba bên cho ngày @d. Chênh lệch luôn tính bằng: hệ thống cho vay trừ bên kia. */
CREATE OR ALTER PROCEDURE rec.usp_reconcile @d date
AS
BEGIN
    SET NOCOUNT ON;
    -- Giao dịch từ 23h được cổng gửi vào file hôm sau: chưa thấy thì chờ, không báo lệch
    DECLARE @cutoff datetime2(0) = DATEADD(hour, 23, CONVERT(datetime2(0), @d));

    -- Bảng tạm tạo bằng CREATE TABLE lấy collation của tempdb, khác với database này, nên phải nói rõ
    CREATE TABLE #found (
        break_type varchar(20) COLLATE DATABASE_DEFAULT NOT NULL, ref_key varchar(24) COLLATE DATABASE_DEFAULT NOT NULL,
        payment_code varchar(20) COLLATE DATABASE_DEFAULT NULL, contract_code varchar(16) COLLATE DATABASE_DEFAULT NULL,
        event_date date NOT NULL, lms_amount decimal(18,0) NOT NULL, other_amount decimal(18,0) NOT NULL,
        PRIMARY KEY (break_type, ref_key));

    /* =============== 1. Hệ thống cho vay với cổng thanh toán =============== */
    SELECT payment_code, contract_code, amount, paid_at, status
    INTO #lms FROM core.payment WHERE channel <> 'CASH';
    CREATE UNIQUE CLUSTERED INDEX cx ON #lms (payment_code);

    -- Bước 1: ghép theo mã phiếu thu. Nếu cổng có nhiều giao dịch cho một phiếu, giữ giao dịch khớp tiền và sớm nhất.
    SELECT g.gateway_ref, g.contract_code, g.amount, g.txn_at, g.status,
           l.payment_code, l.amount AS lms_amount, l.status AS lms_status,
           ROW_NUMBER() OVER (PARTITION BY l.payment_code, g.status ORDER BY ABS(g.amount - l.amount), g.txn_at, g.gateway_ref) AS rn
    INTO #by_ref
    FROM core.gateway_txn g JOIN #lms l ON l.payment_code = g.order_ref;
    CREATE CLUSTERED INDEX cx ON #by_ref (payment_code);

    INSERT #found
    SELECT 'DUPLICATE_GW', gateway_ref, payment_code, contract_code, CONVERT(date, txn_at), 0, amount
    FROM #by_ref WHERE status = 'SUCCESS' AND rn > 1;

    INSERT #found
    SELECT 'AMOUNT_DIFF_GW', payment_code, payment_code, contract_code, CONVERT(date, txn_at), lms_amount, amount
    FROM #by_ref WHERE status = 'SUCCESS' AND rn = 1 AND lms_status = 'POSTED' AND amount <> lms_amount;

    INSERT #found   -- cho vay đã huỷ, cổng vẫn giữ tiền
    SELECT 'STATUS_DIFF_GW', payment_code, payment_code, contract_code, CONVERT(date, txn_at), 0, amount
    FROM #by_ref WHERE status = 'SUCCESS' AND rn = 1 AND lms_status = 'REVERSED';

    INSERT #found   -- cổng đã hoàn tiền, cho vay vẫn ghi thu
    SELECT 'STATUS_DIFF_GW', r.payment_code, r.payment_code, r.contract_code, CONVERT(date, r.txn_at), r.lms_amount, 0
    FROM #by_ref r
    WHERE r.status = 'REFUNDED' AND r.rn = 1 AND r.lms_status = 'POSTED'
      AND NOT EXISTS (SELECT 1 FROM #by_ref s WHERE s.payment_code = r.payment_code AND s.status = 'SUCCESS');

    -- Bước 2: phần còn lại ghép theo hợp đồng + số tiền + thời gian gần nhất, một đổi một.
    SELECT l.payment_code, l.contract_code, l.amount, l.paid_at
    INTO #l_left FROM #lms l
    WHERE l.status = 'POSTED' AND NOT EXISTS (SELECT 1 FROM #by_ref r WHERE r.payment_code = l.payment_code);

    SELECT g.gateway_ref, g.contract_code, g.amount, g.txn_at
    INTO #g_left FROM core.gateway_txn g
    WHERE g.status = 'SUCCESS' AND NOT EXISTS (SELECT 1 FROM #lms l WHERE l.payment_code = g.order_ref);

    CREATE TABLE #pair (payment_code varchar(20) COLLATE DATABASE_DEFAULT, gateway_ref varchar(24) COLLATE DATABASE_DEFAULT);
    DECLARE @n int = 1;
    WHILE @n > 0   -- mỗi vòng chỉ nhận cặp mà hai bên cùng chọn nhau; thường xong sau 1 hoặc 2 vòng
    BEGIN
        TRUNCATE TABLE #pair;
        WITH candidate AS (
            SELECT l.payment_code, g.gateway_ref,
                   ROW_NUMBER() OVER (PARTITION BY l.payment_code ORDER BY ABS(DATEDIFF(second, l.paid_at, g.txn_at)), g.gateway_ref) AS l_choice,
                   ROW_NUMBER() OVER (PARTITION BY g.gateway_ref ORDER BY ABS(DATEDIFF(second, l.paid_at, g.txn_at)), l.payment_code) AS g_choice
            FROM #l_left l
            JOIN #g_left g ON g.contract_code = l.contract_code AND g.amount = l.amount
                          AND g.txn_at BETWEEN DATEADD(hour, -1, l.paid_at) AND DATEADD(hour, 1, l.paid_at)
        )
        INSERT #pair SELECT payment_code, gateway_ref FROM candidate WHERE l_choice = 1 AND g_choice = 1;
        SET @n = @@ROWCOUNT;

        INSERT #found
        SELECT 'REF_BROKEN_GW', p.gateway_ref, p.payment_code, l.contract_code, CONVERT(date, l.paid_at), l.amount, l.amount
        FROM #pair p JOIN #l_left l ON l.payment_code = p.payment_code;
        DELETE l FROM #l_left l JOIN #pair p ON p.payment_code = l.payment_code;
        DELETE g FROM #g_left g JOIN #pair p ON p.gateway_ref = g.gateway_ref;
    END;

    INSERT #found
    SELECT 'MISSING_IN_GW', payment_code, payment_code, contract_code, CONVERT(date, paid_at), amount, 0
    FROM #l_left WHERE paid_at < @cutoff;

    INSERT #found
    SELECT 'MISSING_IN_LMS', gateway_ref, NULL, contract_code, CONVERT(date, txn_at), 0, amount
    FROM #g_left;

    /* =============== 2. Hệ thống cho vay với sổ kế toán (tài khoản 131) =============== */
    SELECT ref_no, SUM(credit - debit) AS net_amount, COUNT(DISTINCT IIF(credit > 0, voucher_no, NULL)) AS vouchers,
           MIN(IIF(credit > 0, posting_date, NULL)) AS first_posting
    INTO #gl
    FROM core.gl_entry WHERE account_code = '131'
    GROUP BY ref_no;
    CREATE UNIQUE CLUSTERED INDEX cx ON #gl (ref_no);

    INSERT #found
    SELECT x.break_type, p.payment_code, p.payment_code, p.contract_code, CONVERT(date, p.paid_at), e.expected, ISNULL(g.net_amount, 0)
    FROM core.payment p
    LEFT JOIN #gl g ON g.ref_no = p.payment_code
    CROSS APPLY (SELECT IIF(p.status = 'POSTED', p.amount, 0) AS expected) e
    CROSS APPLY (SELECT CASE
            WHEN g.ref_no IS NULL AND p.status = 'POSTED' THEN 'MISSING_IN_GL'
            WHEN g.vouchers > 1 AND g.net_amount = e.expected * g.vouchers AND e.expected > 0 THEN 'DUPLICATE_GL'
            WHEN g.net_amount <> e.expected THEN 'AMOUNT_DIFF_GL'
            WHEN EOMONTH(g.first_posting) <> EOMONTH(p.paid_at) THEN 'WRONG_PERIOD_GL' END AS break_type) x
    WHERE x.break_type IS NOT NULL;

    INSERT #found
    SELECT 'ORPHAN_GL', g.voucher_no, NULL, NULL, MIN(g.posting_date), 0, SUM(g.credit - g.debit)
    FROM core.gl_entry g
    WHERE g.account_code = '131' AND NOT EXISTS (SELECT 1 FROM core.payment p WHERE p.payment_code = g.ref_no)
    GROUP BY g.voucher_no;

    INSERT #found   -- lỗi nội bộ của chứng từ: lms_amount = other_amount để không tính vào chênh lệch hai bên
    SELECT 'UNBALANCED_GL', voucher_no, MIN(ref_no), NULL, MIN(posting_date), SUM(credit), SUM(credit)
    FROM core.gl_entry GROUP BY voucher_no HAVING SUM(debit) <> SUM(credit);

    /* =============== 3. Cập nhật danh sách lệch =============== */
    -- Lệch đã đóng bằng tay thì giữ nguyên, trừ khi số tiền thay đổi
    UPDATE b SET last_seen = @d, lms_amount = f.lms_amount, other_amount = f.other_amount, resolved_on = NULL,
                 status = 'OPEN', closed_by = NULL
    FROM rec.break_item b JOIN #found f ON f.break_type = b.break_type AND f.ref_key = b.ref_key
    WHERE b.status <> 'CLOSED' OR b.lms_amount <> f.lms_amount OR b.other_amount <> f.other_amount;

    UPDATE b SET status = 'AUTO_RESOLVED', resolved_on = @d
    FROM rec.break_item b
    WHERE b.status = 'OPEN' AND NOT EXISTS (SELECT 1 FROM #found f WHERE f.break_type = b.break_type AND f.ref_key = b.ref_key);

    INSERT rec.break_item (break_type, ref_key, payment_code, contract_code, event_date, lms_amount, other_amount, first_seen, last_seen)
    SELECT f.break_type, f.ref_key, f.payment_code, f.contract_code, f.event_date, f.lms_amount, f.other_amount, @d, @d
    FROM #found f
    WHERE NOT EXISTS (SELECT 1 FROM rec.break_item b WHERE b.break_type = f.break_type AND b.ref_key = f.ref_key);

    /* =============== 4. Tổng kiểm soát =============== */
    DELETE rec.run_summary WHERE run_date = @d;

    INSERT rec.run_summary (run_date, side, lms_count, lms_amount, other_count, other_amount, pending_count, pending_amount, break_count, break_amount)
    SELECT @d, 'GW', l.n, l.amount, g.n, g.amount, w.n, w.amount, b.n, b.amount
    FROM (SELECT COUNT(*) AS n, ISNULL(SUM(amount), 0) AS amount FROM #lms WHERE status = 'POSTED') l
    CROSS JOIN (SELECT COUNT(*) AS n, ISNULL(SUM(amount), 0) AS amount FROM core.gateway_txn WHERE status = 'SUCCESS') g
    CROSS JOIN (SELECT COUNT(*) AS n, ISNULL(SUM(amount), 0) AS amount FROM #l_left WHERE paid_at >= @cutoff) w
    CROSS JOIN (SELECT COUNT(*) AS n, ISNULL(SUM(f.lms_amount - f.other_amount), 0) AS amount
                FROM #found f JOIN rec.break_type t ON t.break_type = f.break_type WHERE t.side = 'GW') b
    UNION ALL
    SELECT @d, 'GL', l.n, l.amount, g.n, g.amount, 0, 0, b.n, b.amount
    FROM (SELECT COUNT(*) AS n, ISNULL(SUM(amount), 0) AS amount FROM core.payment WHERE status = 'POSTED') l
    CROSS JOIN (SELECT COUNT(*) AS n, ISNULL(SUM(net_amount), 0) AS amount FROM #gl) g
    CROSS JOIN (SELECT COUNT(*) AS n, ISNULL(SUM(f.lms_amount - f.other_amount), 0) AS amount
                FROM #found f JOIN rec.break_type t ON t.break_type = f.break_type WHERE t.side = 'GL') b;

    IF EXISTS (SELECT 1 FROM rec.run_summary WHERE run_date = @d AND unexplained_amount <> 0)
        THROW 50003, N'Còn chênh lệch chưa giải thích được giữa hai bên', 1;
END;
GO

/* Kế toán xác nhận đã xử lý một lệch */
CREATE OR ALTER PROCEDURE rec.usp_close_break @break_id int, @user nvarchar(100), @note nvarchar(500)
AS
BEGIN
    SET NOCOUNT ON;
    IF NULLIF(TRIM(@note), N'') IS NULL THROW 50004, N'Phải ghi lý do khi đóng một lệch', 1;
    UPDATE rec.break_item SET status = 'CLOSED', closed_by = @user, note = @note, resolved_on = last_seen
    WHERE break_id = @break_id AND status = 'OPEN';
    IF @@ROWCOUNT = 0 THROW 50005, N'Lệch không tồn tại hoặc không còn mở', 1;
END;
GO
