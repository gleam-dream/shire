SELECT day_kwh, night_kwh, kind, version, verifying
FROM metering.readings WHERE household = $1 AND month = $2
