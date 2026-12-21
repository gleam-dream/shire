-- An account and what it still owes: the read behind the credit limit.
-- The sum of bigints is a numeric, which Squirrel would decode as a float,
-- so it goes back to bigint here.
SELECT limit_cents, credit_cents, (
  SELECT coalesce(sum(amount_cents - paid_cents), 0)::bigint
  FROM ledger.invoices
  WHERE account_id = accounts.id AND status = 'open'
) AS "open_cents!"
FROM ledger.accounts
WHERE id = $1
