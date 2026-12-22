-- A page of receipts after the key `$1`, `$2`, whatever their release, each with what
-- it still waits for: itself if its answer is owed, or the reply that the one
-- who asked has not taken. The text of a reply begins with the receipt that it is
-- for, as `coding.pack` writes it. The receipt of a reply goes with its request.
SELECT j.shard, j.id, j.machine, j.command, j.moment,
  CASE WHEN o.turn IS NULL THEN o.id ELSE p.id END AS "waiting?"
FROM folio_journal j
LEFT JOIN folio_obligations o ON o.id = j.id
LEFT JOIN folio_pending p ON p.id = o.reply AND starts_with(p.command,
  translate(encode(convert_to(o.id, 'UTF8'::name), 'base64'::text), '+/='::text || chr(10), '-_'::text) || '.'::text)
WHERE (j.shard, j.id) > ($1::smallint, $2) AND NOT starts_with(j.machine, 'folio_reply:'::text)
ORDER BY j.shard, j.id LIMIT 500
