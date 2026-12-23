-- Consume an item, if it is still the one that was read. `$5` holds its slot,
-- or nothing. A resume sets its depth to 0, so what was read before is another.
DELETE FROM shire_pending
WHERE id = $1 AND due = $2 AND machine = $3 AND command = $4
  AND slot IS NOT DISTINCT FROM ($5::text[])[1]
  AND depth = $7 AND NOT paused AND available <= $6
