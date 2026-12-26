CREATE INDEX ix_lab_payment_paid_at ON lab.payment (paid_at) INCLUDE (channel, amount);
