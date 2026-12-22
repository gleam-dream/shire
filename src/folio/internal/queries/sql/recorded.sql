-- A page of receipts after the key `$1`, `$2`, whatever their release, each with what
-- it still waits for: itself if its answer is owed, or the reply that the one
-- who asked has not taken. The receipt of a reply goes with its request.
SELECT j.shard, j.id, j.machine, j.command, j.moment,
  CASE WHEN o.turn IS NULL THEN o.id ELSE p.id END AS "waiting?"
FROM folio_journal j
LEFT JOIN folio_obligations o ON o.id = j.id
LEFT JOIN folio_pending p ON p.id = o.reply
WHERE (j.shard, j.id) > ($1::smallint, $2) AND NOT starts_with(j.machine, 'folio_reply:'::text)
ORDER BY j.shard, j.id LIMIT 500
