-- The third parameter holds one visit or none: Squirrel has no nullable parameter.
INSERT INTO metering.meters (household, state, visit_at, missed_before)
VALUES ($1, $2, ($3::timestamp[])[1], $4)
ON CONFLICT (household) DO UPDATE
SET state = excluded.state, visit_at = excluded.visit_at,
  missed_before = excluded.missed_before
