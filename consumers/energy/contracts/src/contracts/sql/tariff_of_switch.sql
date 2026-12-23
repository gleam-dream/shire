SELECT tariff, day_price, night_price, monthly_fee, on_sale
FROM contracts.offers JOIN contracts.tariffs USING (tariff)
WHERE household = $1 AND switch = $2
