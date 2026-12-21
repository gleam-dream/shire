-- Every invoice of an account.
SELECT id, amount_cents, paid_cents, due_at, status, stage
FROM ledger.invoices
WHERE account_id = $1
