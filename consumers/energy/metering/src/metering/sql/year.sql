SELECT month, day_kwh, night_kwh, kind, version
FROM metering.readings WHERE household = $1 AND month < $2 AND version IS NOT NULL
ORDER BY month DESC LIMIT 12
