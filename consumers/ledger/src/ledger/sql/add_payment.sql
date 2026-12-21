-- Record a payment.
INSERT INTO ledger.payments
  (account_id, id, invoice_id, amount_cents, applied_cents)
VALUES ($1, $2, $3, $4, $5)
