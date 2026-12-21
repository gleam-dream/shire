-- In the order that `evolve` keeps.
SELECT sku, quantity, status
FROM orders.lines WHERE order_id = $1 ORDER BY sku COLLATE "C"
