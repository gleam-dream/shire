-- The audit of the total: the customers whose balance is not the sum of their
-- open invoices.
SELECT c.id
FROM billing.customers c
LEFT JOIN billing.invoices i ON i.customer_id = c.id AND NOT i.paid
GROUP BY c.id, c.balance_cents
HAVING c.balance_cents <> coalesce(sum(i.cents), 0)
