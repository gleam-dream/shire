-- Every account whose total differs from what its invoices say.
SELECT id
FROM ledger.accounts
WHERE open_cents <> (
  SELECT coalesce(sum(amount_cents - paid_cents), 0)
  FROM ledger.invoices
  WHERE account_id = accounts.id AND status = 'open')
ORDER BY id
