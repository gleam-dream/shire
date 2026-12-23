SELECT tariff, day_price, night_price, monthly_fee
FROM billing.periods WHERE household = $1 AND from_month <= $2
ORDER BY from_month DESC LIMIT 1
