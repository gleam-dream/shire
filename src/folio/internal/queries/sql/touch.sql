-- How many commands of the transaction wrote since its claim, this one included.
-- Only a write has a number, so this writes the claim again.
UPDATE folio_instances i SET turn = i.turn
FROM (SELECT owner, cmin::text::bigint AS claimed FROM folio_instances WHERE owner = $1) AS was
WHERE i.owner = was.owner
RETURNING i.cmin::text::bigint - was.claimed AS "commands!"
