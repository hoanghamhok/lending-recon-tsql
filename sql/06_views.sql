/* View cho Power BI, Superset và dashboard. Người đọc báo cáo chỉ cần quyền trên schema mart. */
CREATE OR ALTER VIEW mart.dim_loan AS
SELECT l.contract_code, l.principal, l.term_months, l.disbursed_on, DATEFROMPARTS(YEAR(l.disbursed_on), MONTH(l.disbursed_on), 1) AS cohort_month,
       l.product_code, pr.product_name, l.branch_code, pv.province_name, pv.region
FROM core.loan l
JOIN core.product pr ON pr.product_code = l.product_code
JOIN core.branch b ON b.branch_code = l.branch_code
JOIN core.province pv ON pv.province_code = b.province_code;
GO
/* Chất lượng danh mục theo ngày chụp, so với lần chụp cuối tháng trước đó */
CREATE OR ALTER VIEW mart.v_portfolio_monthly AS
WITH m AS (
    SELECT s.snapshot_date, COUNT(*) AS loans, SUM(s.outstanding_principal) AS outstanding, SUM(s.overdue_amount) AS overdue_amount,
           SUM(IIF(s.debt_group >= 3, s.outstanding_principal, 0)) AS bad_debt
    FROM mart.fact_loan_snapshot s
    JOIN mart.dim_date d ON d.date_key = s.snapshot_date
    WHERE d.is_month_end = 1 OR s.snapshot_date = (SELECT MAX(snapshot_date) FROM mart.fact_loan_snapshot)
    GROUP BY s.snapshot_date
)
SELECT snapshot_date, loans, outstanding, overdue_amount, bad_debt,
       CAST(100.0 * bad_debt / NULLIF(outstanding, 0) AS decimal(6,2)) AS bad_debt_pct,
       outstanding - LAG(outstanding) OVER (ORDER BY snapshot_date) AS outstanding_change
FROM m;
GO
CREATE OR ALTER VIEW mart.v_portfolio_latest AS
SELECT s.snapshot_date, l.region, l.province_name, l.branch_code, l.product_name, s.debt_group,
       COUNT(*) AS loans, SUM(s.outstanding_principal) AS outstanding, SUM(s.overdue_amount) AS overdue_amount
FROM mart.fact_loan_snapshot s JOIN mart.dim_loan l ON l.contract_code = s.contract_code
WHERE s.snapshot_date = (SELECT MAX(snapshot_date) FROM mart.fact_loan_snapshot)
GROUP BY s.snapshot_date, l.region, l.province_name, l.branch_code, l.product_name, s.debt_group;
GO
/* Ma trận dịch chuyển nhóm nợ giữa hai lần chụp cuối tháng liền nhau. to_group = 0: đã tất toán */
CREATE OR ALTER VIEW mart.v_debt_migration AS
WITH pair AS (
    SELECT date_key AS from_date, EOMONTH(date_key, 1) AS to_date FROM mart.dim_date
    WHERE is_month_end = 1 AND EOMONTH(date_key, 1) <= (SELECT MAX(snapshot_date) FROM mart.fact_loan_snapshot)
)
SELECT p.from_date, p.to_date, a.debt_group AS from_group, ISNULL(b.debt_group, 0) AS to_group, COUNT(*) AS loans,
       CAST(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (PARTITION BY p.from_date, a.debt_group) AS decimal(6,2)) AS pct_of_group
FROM pair p
JOIN mart.fact_loan_snapshot a ON a.snapshot_date = p.from_date
LEFT JOIN mart.fact_loan_snapshot b ON b.snapshot_date = p.to_date AND b.contract_code = a.contract_code
GROUP BY p.from_date, p.to_date, a.debt_group, ISNULL(b.debt_group, 0);
GO
CREATE OR ALTER VIEW mart.v_collection_daily AS
SELECT paid_date, channel, COUNT(*) AS payments, SUM(amount) AS amount, SUM(fee_amount) AS fee_amount,
       SUM(interest_amount) AS interest_amount, SUM(principal_amount) AS principal_amount, SUM(unallocated_amount) AS unallocated_amount
FROM mart.fact_payment GROUP BY paid_date, channel;
GO
CREATE OR ALTER VIEW mart.v_break AS
SELECT b.break_id, b.break_type, t.description, t.side, t.severity, b.ref_key, b.payment_code, b.contract_code, l.branch_code, l.province_name,
       b.event_date, b.lms_amount, b.other_amount, b.diff_amount, b.status, b.first_seen, b.resolved_on, b.closed_by, b.note,
       DATEDIFF(day, b.event_date, r.last_run) AS age_days,
       CASE WHEN DATEDIFF(day, b.event_date, r.last_run) <= 1 THEN '0-1' WHEN DATEDIFF(day, b.event_date, r.last_run) <= 7 THEN '2-7'
            WHEN DATEDIFF(day, b.event_date, r.last_run) <= 30 THEN '8-30' ELSE '>30' END AS age_bucket
FROM rec.break_item b
JOIN rec.break_type t ON t.break_type = b.break_type
LEFT JOIN mart.dim_loan l ON l.contract_code = b.contract_code
CROSS JOIN (SELECT MAX(run_date) AS last_run FROM rec.run_summary) r;
GO
CREATE OR ALTER VIEW mart.v_recon_summary AS
SELECT run_date, side, lms_count, lms_amount, other_count, other_amount, pending_count, pending_amount, break_count, break_amount, unexplained_amount,
       break_count - LAG(break_count) OVER (PARTITION BY side ORDER BY run_date) AS break_count_change
FROM rec.run_summary;
GO
CREATE ROLE report_reader;
GRANT SELECT ON SCHEMA::mart TO report_reader;
GO
