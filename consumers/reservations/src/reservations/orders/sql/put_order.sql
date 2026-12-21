-- A new order, or the next status of one: nothing else about it changes.
INSERT INTO orders.orders (order_id, customer, expires_at, status)
VALUES ($1, $2, $3, $4)
ON CONFLICT (order_id) DO UPDATE SET status = excluded.status
