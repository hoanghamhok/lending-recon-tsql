/* Phân bổ tiền thu vào phí, lãi, gốc: kỳ cũ trước, trong một kỳ thì phí, lãi rồi tới gốc.

   Đặt cả hai phía lên cùng một trục luỹ kế của hợp đồng:
     khoản phải thu chiếm đoạn (due_from, due_to], khoản đã thu chiếm đoạn (paid_from, paid_to].
   Hai đoạn giao nhau bao nhiêu thì khoản thu đó trả bấy nhiêu cho khoản phải thu đó.
   Nhờ vậy không cần con trỏ hay vòng lặp. */
CREATE OR ALTER PROCEDURE core.usp_allocate_payments @business_date date
AS
BEGIN
    SET NOCOUNT ON;
    -- Chỉ tính lại hợp đồng có phiếu thu mới hoặc bị sửa trong ngày. Phiếu bị huỷ làm đổi cả các lần phân bổ sau nó.
    SELECT DISTINCT contract_code INTO #touched FROM core.payment WHERE source_date = @business_date;
    CREATE UNIQUE CLUSTERED INDEX cx ON #touched (contract_code);

    SELECT p.contract_code, p.payment_code,
           SUM(p.amount) OVER (w ROWS UNBOUNDED PRECEDING) - p.amount AS paid_from,
           SUM(p.amount) OVER (w ROWS UNBOUNDED PRECEDING) AS paid_to
    INTO #paid
    FROM core.payment p JOIN #touched t ON t.contract_code = p.contract_code
    WHERE p.status = 'POSTED'
    WINDOW w AS (PARTITION BY p.contract_code ORDER BY p.paid_at, p.payment_code);
    CREATE CLUSTERED INDEX cx ON #paid (contract_code, paid_from);

    DELETE a FROM core.payment_allocation a JOIN #touched t ON t.contract_code = a.contract_code;

    INSERT core.payment_allocation (payment_code, contract_code, seq, installment_no, component, amount)
    SELECT p.payment_code, p.contract_code, d.seq, d.installment_no, d.component,
           LEAST(d.due_to, p.paid_to) - GREATEST(d.due_from, p.paid_from)
    FROM #paid p
    JOIN core.due_component d
      ON d.contract_code = p.contract_code AND d.due_from < p.paid_to AND d.due_to > p.paid_from;

    /* bảng fact ở mức phiếu thu */
    DELETE f FROM mart.fact_payment f JOIN #touched t ON t.contract_code = f.contract_code;

    INSERT mart.fact_payment (payment_code, contract_code, paid_date, channel, amount, fee_amount, interest_amount, principal_amount)
    SELECT p.payment_code, p.contract_code, CONVERT(date, p.paid_at), p.channel, p.amount,
           ISNULL(a.fee, 0), ISNULL(a.interest, 0), ISNULL(a.principal, 0)
    FROM core.payment p
    JOIN #touched t ON t.contract_code = p.contract_code
    LEFT JOIN (
        SELECT a.contract_code, a.payment_code,
               SUM(IIF(a.component = 'FEE', a.amount, 0)) AS fee,
               SUM(IIF(a.component = 'INTEREST', a.amount, 0)) AS interest,
               SUM(IIF(a.component = 'PRINCIPAL', a.amount, 0)) AS principal
        FROM core.payment_allocation a JOIN #touched t ON t.contract_code = a.contract_code
        GROUP BY a.contract_code, a.payment_code
    ) a ON a.payment_code = p.payment_code
    WHERE p.status = 'POSTED';
END;
GO

/* Ảnh chụp cuối ngày @d: dư nợ gốc, số tiền quá hạn, số ngày quá hạn, nhóm nợ của mọi hợp đồng chưa tất toán */
CREATE OR ALTER PROCEDURE mart.usp_build_snapshot @d date
AS
BEGIN
    SET NOCOUNT ON;
    DELETE mart.fact_loan_snapshot WHERE snapshot_date = @d;

    WITH paid AS (
        SELECT contract_code, SUM(amount) AS paid_total
        FROM core.payment
        WHERE status = 'POSTED' AND paid_at < DATEADD(day, 1, CONVERT(datetime2(0), @d))
        GROUP BY contract_code
    ), unpaid AS (
        SELECT d.contract_code, d.component, d.due_date,
               d.due_to - GREATEST(d.due_from, LEAST(d.due_to, ISNULL(p.paid_total, 0))) AS amount
        FROM core.loan l
        JOIN core.due_component d ON d.contract_code = l.contract_code
        LEFT JOIN paid p ON p.contract_code = l.contract_code
        WHERE l.disbursed_on <= @d
    ), per_loan AS (
        SELECT contract_code,
               SUM(IIF(component = 'PRINCIPAL', amount, 0)) AS outstanding_principal,
               SUM(IIF(due_date < @d, amount, 0)) AS overdue_amount,
               ISNULL(DATEDIFF(day, MIN(IIF(due_date < @d AND amount > 0, due_date, NULL)), @d), 0) AS days_past_due
        FROM unpaid
        GROUP BY contract_code
        HAVING SUM(amount) > 0
    )
    INSERT mart.fact_loan_snapshot (snapshot_date, contract_code, outstanding_principal, overdue_amount, days_past_due, debt_group)
    SELECT @d, contract_code, outstanding_principal, overdue_amount, days_past_due,
           CASE WHEN days_past_due < 10 THEN 1 WHEN days_past_due <= 90 THEN 2 WHEN days_past_due <= 180 THEN 3
                WHEN days_past_due <= 360 THEN 4 ELSE 5 END
    FROM per_loan;
END;
GO
