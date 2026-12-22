-- Count a failure of an item that the poll at `$2` read. The third pauses it,
-- and the row returned says so.
UPDATE folio_pending
SET failures = failures + 1, paused = failures >= 2,
  available = tick + 100 * (1 << least(failures, 6)), reason = $3
FROM (SELECT floor(extract(epoch FROM clock_timestamp()) * 1000::numeric)::bigint AS tick) clock
WHERE id = $1 AND NOT paused AND available <= $2
RETURNING paused
