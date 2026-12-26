SELECT SUM(paid_to) AS checksum, MAX(paid_to) AS largest
FROM (SELECT SUM(amount) OVER (PARTITION BY contract_code ORDER BY payment_id ROWS UNBOUNDED PRECEDING) AS paid_to
      FROM lab.payment) x;
