-- What became of an obligation, for a request that comes again. If it is open
-- and nobody is to hear of it, `$2` is from now on.
WITH heard AS (
  UPDATE folio_obligations SET asker = $2
  WHERE id = $1 AND turn IS NULL AND asker IS NULL
)
SELECT result, detail FROM folio_obligations WHERE id = $1
