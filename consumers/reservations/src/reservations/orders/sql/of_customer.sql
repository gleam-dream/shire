-- What a customer ordered. Take it down before the first `RemoveOrder`.
SELECT order_id FROM orders.orders WHERE customer = $1 ORDER BY order_id
