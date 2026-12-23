INSERT INTO metering.readings (household, month, day_kwh, night_kwh, kind, version, verifying)
VALUES ($1, $2, $3, $4, $5, $6, $7)
ON CONFLICT (household, month) DO UPDATE
SET day_kwh = excluded.day_kwh, night_kwh = excluded.night_kwh,
  kind = excluded.kind, version = excluded.version, verifying = excluded.verifying
