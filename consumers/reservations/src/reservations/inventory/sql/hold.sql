SELECT reference, quantity, expires_at, status
FROM inventory.holds WHERE sku = $1 AND hold_id = $2
