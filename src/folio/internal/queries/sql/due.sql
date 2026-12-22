-- Items due by `$1`, after the item with due time `$3` and ID `$4`.
SELECT id, due, machine, command, slot
FROM folio_pending
WHERE NOT paused AND available <= $1 AND due <= $1 AND (due, id) > ($3, $4)
  AND machine = ANY ($5::text[])
ORDER BY due, id LIMIT $2
