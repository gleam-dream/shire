-- Delete an order with its lines.
WITH lines AS (DELETE FROM orders.lines WHERE order_id = $1)
DELETE FROM orders.orders WHERE order_id = $1
