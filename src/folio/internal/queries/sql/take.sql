-- Consume an item, if it is still the one that was read. `$5` holds its slot,
-- or nothing.
DELETE FROM folio_pending
WHERE id = $1 AND due = $2 AND machine = $3 AND command = $4
  AND slot IS NOT DISTINCT FROM ($5::text[])[1]
  AND NOT paused AND available <= $6
