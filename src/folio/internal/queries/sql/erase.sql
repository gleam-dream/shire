-- Leave of these receipts the digest of the ID and the time it was written.
-- With each goes what it owed, the receipt of the reply to that, and the row
-- of its instance if the latest turn there goes too or is not known, as in an
-- adopted installation. What one of them settled for another receipt stays,
-- and names it by the digest.
WITH settled AS (
  DELETE FROM folio_obligations WHERE id = ANY ($1::text[]) RETURNING reply
), gone AS (
  DELETE FROM folio_journal
  WHERE (shard, id) IN (
    SELECT get_byte(sha256(decode(replace(id, '\'::text, '\\'::text), 'escape'::text)), 0), id
    FROM (SELECT unnest($1::text[]) AS id UNION ALL SELECT reply FROM settled) AS named)
  RETURNING id, owner, recorded_at,
    encode(sha256(convert_to(id, 'UTF8'::name)), 'hex'::text) AS digest
), instances AS (
  DELETE FROM folio_instances i USING gone
  WHERE i.owner = gone.owner
    AND (i.turn IS NULL OR i.turn = gone.id)
), settling AS (
  UPDATE folio_obligations o SET turn = gone.digest
  FROM gone WHERE o.turn = gone.id AND o.id <> ALL ($1::text[])
)
INSERT INTO folio_erased (digest, recorded_at) SELECT digest, recorded_at FROM gone
