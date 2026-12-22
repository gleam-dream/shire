-- Leave of these receipts the digest of the ID and the time it was written.
-- With each goes what it owed, the receipt of the reply to that, and the row
-- of its instance if the latest turn there goes too or is not known, as in an
-- adopted installation. What one of them settled for another receipt stays,
-- and names it by the digest.
WITH settled AS (
  DELETE FROM folio_obligations WHERE id = ANY ($1::text[]) RETURNING reply
), chosen AS (
  SELECT id, owner,
    'erased:'::text || encode(sha256(convert_to(id, 'UTF8'::name)), 'hex'::text) AS digest
  FROM folio_journal
  WHERE result <> 'erased'
    AND id IN (SELECT unnest($1::text[]) UNION ALL SELECT reply FROM settled)
), instances AS (
  DELETE FROM folio_instances i USING chosen
  WHERE i.owner = chosen.owner
    AND (i.turn IS NULL OR i.turn IN (SELECT c.id FROM chosen c))
), settling AS (
  UPDATE folio_obligations o SET turn = chosen.digest
  FROM chosen WHERE o.turn = chosen.id AND o.id <> ALL ($1::text[])
)
UPDATE folio_journal j
SET id = chosen.digest, owner = '', machine = '', command = '', moment = 0,
  result = 'erased', detail = '', trace = 'null'::json
FROM chosen WHERE j.id = chosen.id
