SELECT channel, COUNT(*) AS n, SUM(amount) AS total
FROM lab.payment
WHERE CONVERT(varchar(7), paid_at, 120) = '2026-11'
GROUP BY channel ORDER BY channel;
