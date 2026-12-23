-- Leave of these receipts the digest of the ID and the time it was written. Each
-- is named by all that it was judged by, since under one ID there can be another
-- by now: its ID, workflow, command and time. One that waits for something, as
-- `recorded.sql` says, is not chosen. With each goes what it owed, the receipt of
-- the reply to that, and the row of its instance if the latest turn there goes too.
-- With an answer goes the request: without the answer's digest it would have none.
-- What one of them settled for another receipt stays, and names it by the digest.
-- Each row says whether it was named here, or goes with one that was.
WITH asking AS (SELECT name, since FROM shire_links WHERE event = '' AND asks
), chosen AS (
  SELECT j.shard, j.id
  FROM unnest($1::text[], $2::text[], $3::text[], $4::bigint[]) AS named (id, machine, command, moment)
  JOIN shire_journal j
    ON j.shard = get_byte(sha256(decode(replace(named.id, '\'::text, '\\'::text), 'escape'::text)), 0)
    AND j.id = named.id AND j.machine = named.machine AND j.command = named.command
    AND j.moment = named.moment
  LEFT JOIN shire_obligations o ON o.id = j.id
  LEFT JOIN shire_pending p ON p.id = o.reply
  WHERE (o.id IS NULL OR o.turn IS NOT NULL) AND p.id IS NULL
    AND NOT EXISTS (SELECT FROM shire_pending q
      WHERE starts_with(j.id, $5) AND right(j.id, 6) = ':reply'::text
        AND q.id = substr(j.id, length($5) + 1, greatest(length(j.id) - length($5) - 6, 0))
        AND q.machine IN (SELECT name FROM asking))
    AND (NOT EXISTS (SELECT FROM asking a WHERE a.name = j.machine AND a.since <= j.moment)
      OR EXISTS (SELECT FROM shire_journal r
        WHERE r.shard = get_byte(sha256(decode(replace($5 || j.id || ':reply', '\'::text, '\\'::text), 'escape'::text)), 0)
          AND r.id = $5 || j.id || ':reply')
      OR EXISTS (SELECT FROM shire_erased e
        WHERE e.digest = encode(sha256(convert_to($5 || j.id || ':reply', 'UTF8'::name)), 'hex'::text)))
), requests AS (
  SELECT r.shard, r.id
  FROM (SELECT substr(id, length($5) + 1, greatest(length(id) - length($5) - 6, 0)) AS id FROM chosen
    WHERE starts_with(id, $5) AND right(id, 6) = ':reply'::text) c
  JOIN shire_journal r
    ON r.shard = get_byte(sha256(decode(replace(c.id, '\'::text, '\\'::text), 'escape'::text)), 0)
    AND r.id = c.id AND r.machine IN (SELECT name FROM asking)
), settled AS (
  DELETE FROM shire_obligations o USING chosen WHERE o.id = chosen.id RETURNING o.reply
), replies AS (
  SELECT r.shard, r.id
  FROM settled s
  JOIN shire_journal r
    ON r.shard = get_byte(sha256(decode(replace(s.reply, '\'::text, '\\'::text), 'escape'::text)), 0)
    AND r.id = s.reply
), gone AS (
  DELETE FROM shire_journal
  WHERE (shard, id) IN (SELECT shard, id FROM chosen UNION ALL SELECT shard, id FROM replies
    UNION ALL SELECT shard, id FROM requests)
  RETURNING id, owner, recorded_at,
    encode(sha256(convert_to(id, 'UTF8'::name)), 'hex'::text) AS digest
), instances AS (
  DELETE FROM shire_instances i USING gone
  WHERE i.owner = gone.owner
    AND i.turn = gone.id
), settling AS (
  UPDATE shire_obligations o SET turn = gone.digest
  FROM gone WHERE o.turn = gone.id AND o.id NOT IN (SELECT id FROM chosen)
)
INSERT INTO shire_erased (digest, recorded_at) SELECT digest, recorded_at FROM gone
RETURNING digest IN (
  SELECT encode(sha256(convert_to(id, 'UTF8'::name)), 'hex'::text) FROM chosen) AS "chosen!"
