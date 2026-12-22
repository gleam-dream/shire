-- Postpone an item that the poll at `$2` read, without counting a failure, and
-- keep why. The delay grows with how late the item already is.
UPDATE folio_pending
SET available = tick + least(greatest((tick - due) / 4, 100), 10000), reason = $3
FROM (SELECT floor(extract(epoch FROM clock_timestamp()) * 1000::numeric)::bigint AS tick) clock
WHERE id = $1 AND NOT paused AND available <= $2
