-- Settle what the instance owes, once: a settled row is never written again.
UPDATE folio_obligations SET turn = $2, result = $3, detail = $4
WHERE owner = $1 AND turn IS NULL
RETURNING id, asker, sent
