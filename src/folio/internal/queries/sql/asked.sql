-- The command of an outlet's item, delivered or still pending.
SELECT command FROM folio_journal WHERE id = $1
UNION ALL SELECT command FROM folio_pending WHERE id = $1
LIMIT 1
