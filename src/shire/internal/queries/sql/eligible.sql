-- The item, if `take` would consume it.
SELECT id FROM shire_pending
WHERE id = $1 AND due = $2 AND machine = $3 AND command = $4
  AND slot IS NOT DISTINCT FROM ($5::text[])[1]
  AND depth = $7 AND NOT paused AND available <= $6
