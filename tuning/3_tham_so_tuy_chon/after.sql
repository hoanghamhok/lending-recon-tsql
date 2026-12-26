DECLARE @contract varchar(16) = 'HD00000042A', @branch varchar(10) = NULL;
-- Chỉ ghép điều kiện nào thật sự có. Giá trị vẫn đi qua tham số nên không bị chèn mã và dùng lại được plan.
DECLARE @sql nvarchar(max) = N'/* tuning:3_tham_so_tuy_chon_after */
SELECT COUNT(*) AS n, SUM(amount) AS total, MAX(paid_at) AS last_paid FROM lab.payment WHERE 1 = 1'
    + IIF(@contract IS NULL, N'', N' AND contract_code = @contract')
    + IIF(@branch IS NULL, N'', N' AND branch_code = @branch');
EXEC sys.sp_executesql @sql, N'@contract varchar(16), @branch varchar(10)', @contract, @branch;
