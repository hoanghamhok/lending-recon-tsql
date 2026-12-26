DECLARE @contract varchar(16) = 'HD00000042A', @branch varchar(10) = NULL;
SELECT COUNT(*) AS n, SUM(amount) AS total, MAX(paid_at) AS last_paid
FROM lab.payment
WHERE (@contract IS NULL OR contract_code = @contract) AND (@branch IS NULL OR branch_code = @branch);
