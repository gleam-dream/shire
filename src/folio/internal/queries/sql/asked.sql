-- The command of an outlet's item, delivered or still pending. `$2` is the ID
-- of its receipt after an erasure.
SELECT command, result = 'erased' AS "erased!" FROM folio_journal WHERE id IN ($1, $2)
UNION ALL SELECT command, false FROM folio_pending WHERE id = $1
LIMIT 1
