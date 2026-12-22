SELECT hold_id, quantity, expires_at, status
FROM inventory.holds WHERE sku = $1
