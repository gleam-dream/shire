UPDATE billing.invoices SET paid = true
WHERE customer_id = $1 AND id = $2
