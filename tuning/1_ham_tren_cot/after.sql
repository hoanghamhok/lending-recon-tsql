SELECT channel, COUNT(*) AS n, SUM(amount) AS total
FROM lab.payment
WHERE paid_at >= '2026-11-01' AND paid_at < '2026-12-01'
GROUP BY channel ORDER BY channel;
