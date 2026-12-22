-- Leave of these receipts the digest of the ID and the time it was written. Each
-- is named by its ID and the time of its turn: under one ID there can be another
-- by now. With each goes what it owed, the receipt of the reply to that, and the
-- row of its instance if the latest turn there goes too or is not known, as in
-- an adopted installation. What one of them settled for another receipt stays,
-- and names it by the digest.
WITH chosen AS (
  SELECT j.shard, j.id
  FROM unnest($1::text[], $2::bigint[]) AS named (id, moment)
  JOIN folio_journal j
    ON j.shard = get_byte(sha256(decode(replace(named.id, '\'::text, '\\'::text), 'escape'::text)), 0)
    AND j.id = named.id AND j.moment = named.moment
), settled AS (
  DELETE FROM folio_obligations o USING chosen WHERE o.id = chosen.id RETURNING o.reply
), gone AS (
  DELETE FROM folio_journal
  WHERE (shard, id) IN (
    SELECT shard, id FROM chosen
    UNION ALL
    SELECT get_byte(sha256(decode(replace(reply, '\'::text, '\\'::text), 'escape'::text)), 0), reply
    FROM settled)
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
