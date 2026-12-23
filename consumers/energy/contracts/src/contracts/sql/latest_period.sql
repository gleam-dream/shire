SELECT month, tariff FROM contracts.periods WHERE household = $1 ORDER BY month DESC LIMIT 1
