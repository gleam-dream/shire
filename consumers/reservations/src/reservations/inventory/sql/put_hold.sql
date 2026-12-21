-- A new hold, or the next status of one: nothing else about it changes.
INSERT INTO inventory.holds (sku, hold_id, reference, quantity, expires_at, status)
VALUES ($1, $2, $3, $4, $5, $6)
ON CONFLICT (sku, hold_id) DO UPDATE SET status = excluded.status
