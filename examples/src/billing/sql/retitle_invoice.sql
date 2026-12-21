UPDATE billing.invoices SET title = $3
WHERE customer_id = $1 AND id = $2
