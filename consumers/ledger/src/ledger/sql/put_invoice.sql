-- Issue an invoice, or change what has been paid and where it stands.
INSERT INTO ledger.invoices
  (account_id, id, amount_cents, paid_cents, due_at, status, stage)
VALUES ($1, $2, $3, $4, $5, $6, $7)
ON CONFLICT (account_id, id) DO UPDATE
SET paid_cents = excluded.paid_cents, status = excluded.status,
  stage = excluded.stage
