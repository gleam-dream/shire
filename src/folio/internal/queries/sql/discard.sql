-- Delete a page of the copies that wait in the queue `$1`, after the ID `$2`:
-- how many, and the last of them.
WITH gone AS (
  DELETE FROM folio_pending WHERE id IN (SELECT id FROM folio_pending
    WHERE machine = $1 AND id > $2 ORDER BY id LIMIT 500)
  RETURNING id)
SELECT count(*) AS "discarded!", max(id) AS "last?" FROM gone
