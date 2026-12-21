SELECT hold_id, reference, quantity, expires_at, status
FROM inventory.holds WHERE sku = $1
