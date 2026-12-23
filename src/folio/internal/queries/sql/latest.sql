-- The latest receipts that still have a trace, newest first.
SELECT id, owner, machine, command, moment, result, detail, trace::text AS "trace!", sent
FROM folio_journal WHERE trace::text <> 'null'::text
ORDER BY recorded_at DESC, id DESC LIMIT $1
