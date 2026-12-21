-- What the confirmed holds of one SKU take. Only a stock change asks.
SELECT coalesce(sum(quantity), 0)::bigint AS "quantity!"
FROM inventory.holds WHERE sku = $1 AND status = 'confirmed'
