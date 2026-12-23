-- The last parameter holds one due time or none: Squirrel has no nullable
-- parameter.
INSERT INTO billing.bills (household, month, day_kwh, night_kwh, version, stage, due_at)
VALUES ($1, $2, $3, $4, $5, $6, ($7::timestamp[])[1])
ON CONFLICT (household, month) DO UPDATE
SET day_kwh = excluded.day_kwh, night_kwh = excluded.night_kwh,
  version = excluded.version, stage = excluded.stage, due_at = excluded.due_at
