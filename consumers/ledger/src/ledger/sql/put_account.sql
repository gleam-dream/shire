-- Open an account, or change its limit and credit.
INSERT INTO ledger.accounts (id, limit_cents, credit_cents)
VALUES ($1, $2, $3)
ON CONFLICT (id) DO UPDATE
SET limit_cents = excluded.limit_cents, credit_cents = excluded.credit_cents
