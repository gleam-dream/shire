-- Items due now, after the item with due time `$1` and ID `$2`, each with the
-- time of this statement. One that follows an item in the queue waits for it.
SELECT id, due, machine, command, slot, line, place, depth, tick AS "tick!"
FROM folio_pending p CROSS JOIN
  (SELECT floor(extract(epoch FROM statement_timestamp()) * 1000::numeric)::bigint AS tick) clock
WHERE NOT paused AND available <= tick AND due <= tick AND (due, id) > ($1, $2)
  AND machine = ANY ($4::text[])
  AND (place = 0 OR NOT EXISTS (SELECT FROM folio_pending b
    WHERE b.line = p.line AND b.place < p.place))
ORDER BY due, id LIMIT $3
