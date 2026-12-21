SELECT title, cents, paid FROM billing.invoices
WHERE customer_id = $1 AND id = $2
