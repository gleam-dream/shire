-- Resume a page of the items that are paused for the reason `$1`, after the ID
-- `$2`: how many, and the last of them.
WITH resumed AS (
  UPDATE shire_pending SET paused = false, available = 0, failures = 0, depth = 0,
    reason = ''
  WHERE id IN (SELECT id FROM shire_pending
    WHERE paused AND reason = $1 AND id > $2 ORDER BY id LIMIT 500)
  RETURNING id)
SELECT count(*) AS "resumed!", max(id) AS "last?" FROM resumed
