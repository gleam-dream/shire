SELECT month FROM billing.bills WHERE household = $1 AND month >= $2 ORDER BY month
