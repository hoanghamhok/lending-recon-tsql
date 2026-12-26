SELECT SUM(paid_to) AS checksum, MAX(paid_to) AS largest
FROM (SELECT p.payment_id, (SELECT SUM(q.amount) FROM lab.payment q
                            WHERE q.contract_code = p.contract_code AND q.payment_id <= p.payment_id) AS paid_to
      FROM lab.payment p) x;
