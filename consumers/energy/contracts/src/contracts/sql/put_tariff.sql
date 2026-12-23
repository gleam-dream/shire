INSERT INTO contracts.tariffs (tariff, day_price, night_price, monthly_fee, on_sale)
VALUES ($1, $2, $3, $4, $5)
ON CONFLICT (tariff) DO UPDATE SET on_sale = excluded.on_sale
