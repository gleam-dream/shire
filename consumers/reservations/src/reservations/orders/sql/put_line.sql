-- A new line, or the next status of one: nothing else about it changes.
INSERT INTO orders.lines (order_id, sku, quantity, status)
VALUES ($1, $2, $3, $4)
ON CONFLICT (order_id, sku) DO UPDATE SET status = excluded.status
