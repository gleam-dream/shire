-- Items due now, after the item with due time `$1` and ID `$2`, each with the
-- time of this statement.
SELECT id, due, machine, command, slot, tick AS "tick!"
FROM folio_pending CROSS JOIN
  (SELECT floor(extract(epoch FROM statement_timestamp()) * 1000::numeric)::bigint AS tick) clock
WHERE NOT paused AND available <= tick AND due <= tick AND (due, id) > ($1, $2)
  AND machine = ANY ($4::text[])
ORDER BY due, id LIMIT $3
