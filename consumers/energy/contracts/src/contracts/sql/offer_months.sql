SELECT month, version FROM contracts.offer_months WHERE household = $1 AND offer = $2 ORDER BY month
