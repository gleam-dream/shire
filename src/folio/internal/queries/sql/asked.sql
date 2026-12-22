-- The command of an outlet's item, delivered or still pending. `$2` is the
-- digest of its ID.
SELECT ''::text AS command, true AS "erased!" FROM folio_erased WHERE digest = $2
UNION ALL SELECT command, false FROM folio_journal WHERE id = $1
UNION ALL SELECT command, false FROM folio_pending WHERE id = $1
LIMIT 1
