-- An account alone, for a decision that no open total can change.
SELECT limit_cents, credit_cents
FROM ledger.accounts
WHERE id = $1
