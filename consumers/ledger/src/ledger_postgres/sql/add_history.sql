-- Years of paid invoices of 100, written straight into the table: $2 of them.
INSERT INTO ledger.invoices
  (account_id, id, amount_cents, paid_cents, due_at, status, stage)
SELECT $1, 'old-' || n, 100, 100, 0, 'paid', 'current'
FROM generate_series(1, $2::integer) AS n
