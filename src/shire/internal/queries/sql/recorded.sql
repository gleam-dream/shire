-- A page of receipts after the key `$1`, `$2`, whatever their release, each with what
-- it still waits for: itself if its answer is owed or has not come, the reply that
-- the one who asked has not taken, or the request that this one answers and whose
-- delivery is not recorded. `$3` and the ID of a request begin the ID of its
-- answer. The receipt of a reply that was taken goes with its request.
-- What an outlet delivered before its first link asked for no answer.
WITH asking AS (SELECT name, since FROM shire_links WHERE event = '' AND asks)
SELECT j.shard, j.id, j.machine, j.command, j.moment,
  coalesce(CASE WHEN o.turn IS NULL THEN o.id ELSE p.id END, q.id,
    CASE WHEN EXISTS (SELECT FROM asking a WHERE a.name = j.machine AND a.since <= j.moment)
      AND NOT EXISTS (SELECT FROM shire_journal r
        WHERE r.shard = get_byte(sha256(decode(replace($3 || j.id || ':reply', '\'::text, '\\'::text), 'escape'::text)), 0)
          AND r.id = $3 || j.id || ':reply')
      AND NOT EXISTS (SELECT FROM shire_erased e
        WHERE e.digest = encode(sha256(convert_to($3 || j.id || ':reply', 'UTF8'::name)), 'hex'::text))
    THEN j.id END) AS "waiting?"
FROM shire_journal j
LEFT JOIN shire_obligations o ON o.id = j.id
LEFT JOIN shire_pending p ON p.id = o.reply
LEFT JOIN shire_pending q ON starts_with(j.id, $3) AND right(j.id, 6) = ':reply'::text
  AND q.id = substr(j.id, length($3) + 1, greatest(length(j.id) - length($3) - 6, 0))
  AND q.machine IN (SELECT name FROM asking)
WHERE (j.shard, j.id) > ($1::smallint, $2) AND NOT starts_with(j.machine, 'shire_reply:'::text)
ORDER BY j.shard, j.id LIMIT 500
