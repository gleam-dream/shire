-- Whether an account's payment is recorded.
SELECT EXISTS (
  SELECT FROM ledger.payments WHERE account_id = $1 AND id = $2
) AS "found!"
