CREATE INDEX ix_lab_payment_contract ON lab.payment (contract_code, payment_id) INCLUDE (amount);
