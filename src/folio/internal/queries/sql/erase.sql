-- Leave of these receipts the digest of the ID and the time it was written. Each
-- is named by all that it was judged by, since under one ID there can be another
-- by now: its ID, workflow, command and time. One that waits for something, as
-- `recorded.sql` says, is not chosen. With each goes what it owed, the receipt of
-- the reply to that, and the row of its instance if the latest turn there goes too
-- or is not known, as in an adopted installation. The text of a reply says whose it
-- is: see `recorded.sql`. What one of them settled for another receipt stays, and
-- names it by the digest. Each row says whether it was named here, or is a reply.
WITH chosen AS (
  SELECT j.shard, j.id
  FROM unnest($1::text[], $2::text[], $3::text[], $4::bigint[]) AS named (id, machine, command, moment)
  JOIN folio_journal j
    ON j.shard = get_byte(sha256(decode(replace(named.id, '\'::text, '\\'::text), 'escape'::text)), 0)
    AND j.id = named.id AND j.machine = named.machine AND j.command = named.command
    AND j.moment = named.moment
  LEFT JOIN folio_obligations o ON o.id = j.id
  LEFT JOIN folio_pending p ON p.id = o.reply AND starts_with(p.command,
    translate(encode(convert_to(o.id, 'UTF8'::name), 'base64'::text), '+/='::text || chr(10), '-_'::text) || '.'::text)
  WHERE (o.id IS NULL OR o.turn IS NOT NULL) AND p.id IS NULL
), settled AS (
  DELETE FROM folio_obligations o USING chosen WHERE o.id = chosen.id RETURNING o.id, o.reply
), replies AS (
  SELECT r.shard, r.id
  FROM settled s
  JOIN folio_journal r
    ON r.shard = get_byte(sha256(decode(replace(s.reply, '\'::text, '\\'::text), 'escape'::text)), 0)
    AND r.id = s.reply AND starts_with(r.command,
      translate(encode(convert_to(s.id, 'UTF8'::name), 'base64'::text), '+/='::text || chr(10), '-_'::text) || '.'::text)
), gone AS (
  DELETE FROM folio_journal
  WHERE (shard, id) IN (SELECT shard, id FROM chosen UNION ALL SELECT shard, id FROM replies)
  RETURNING id, owner, recorded_at,
    encode(sha256(convert_to(id, 'UTF8'::name)), 'hex'::text) AS digest
), instances AS (
  DELETE FROM folio_instances i USING gone
  WHERE i.owner = gone.owner
    AND (i.turn IS NULL OR i.turn = gone.id)
), settling AS (
  UPDATE folio_obligations o SET turn = gone.digest
  FROM gone WHERE o.turn = gone.id AND o.id NOT IN (SELECT id FROM chosen)
)
INSERT INTO folio_erased (digest, recorded_at) SELECT digest, recorded_at FROM gone
RETURNING digest IN (
  SELECT encode(sha256(convert_to(id, 'UTF8'::name)), 'hex'::text) FROM chosen) AS "chosen!"
