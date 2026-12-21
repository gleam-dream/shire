INSERT INTO billing.customers (id, balance_cents) VALUES ($1, $2)
ON CONFLICT (id) DO UPDATE SET balance_cents = excluded.balance_cents
