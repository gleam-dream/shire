-- Delete an account with its settled history.
WITH payments AS (
  DELETE FROM ledger.payments WHERE account_id = $1
), invoices AS (
  DELETE FROM ledger.invoices WHERE account_id = $1
)
DELETE FROM ledger.accounts WHERE id = $1
