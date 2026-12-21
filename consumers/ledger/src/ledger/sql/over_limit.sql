-- The audit to schedule: every account that owes more than its limit.
-- A row means that some writer did not load the open total. It takes no
-- parameter and writes nothing, so psql can run this file as it is.
SELECT
  accounts.id,
  accounts.limit_cents,
  sum(invoices.amount_cents - invoices.paid_cents)::bigint AS "open_cents!"
FROM ledger.accounts
JOIN ledger.invoices ON invoices.account_id = accounts.id
WHERE invoices.status = 'open'
GROUP BY accounts.id
HAVING sum(invoices.amount_cents - invoices.paid_cents) > accounts.limit_cents
ORDER BY accounts.id
