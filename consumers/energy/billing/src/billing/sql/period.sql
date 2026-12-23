SELECT tariff, day_price, night_price, monthly_fee
FROM billing.periods WHERE household = $1 AND from_month = $2
