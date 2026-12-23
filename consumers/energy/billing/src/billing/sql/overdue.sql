-- A page of what `payment_overdue` said and still holds.
SELECT household, month, due_at FROM billing.bills
WHERE stage = 'overdue' AND (household, month) > ($1, $2)
ORDER BY household, month LIMIT $3
