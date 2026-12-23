SELECT version, tariff, cents
FROM billing.lines WHERE household = $1 AND month = $2 ORDER BY number
