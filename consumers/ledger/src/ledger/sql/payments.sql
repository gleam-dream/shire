-- Every payment of an account.
SELECT id, invoice_id, amount_cents, applied_cents
FROM ledger.payments
WHERE account_id = $1
