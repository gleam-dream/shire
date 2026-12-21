INSERT INTO adv_poison.accounts (id, status, total) VALUES ($1, $2, $3)
ON CONFLICT (id) DO UPDATE SET status = excluded.status, total = excluded.total
