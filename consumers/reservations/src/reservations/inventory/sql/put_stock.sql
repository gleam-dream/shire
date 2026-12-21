INSERT INTO inventory.skus (sku, stock) VALUES ($1, $2)
ON CONFLICT (sku) DO UPDATE SET stock = excluded.stock
