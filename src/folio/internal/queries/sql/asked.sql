-- The message of an outlet's item, delivered or still pending. `$2` is the
-- digest of its ID.
SELECT ''::text AS machine, ''::text AS command, true AS "erased!" FROM folio_erased WHERE digest = $2
UNION ALL SELECT machine, command, false FROM folio_journal
  WHERE shard = get_byte(sha256(decode(replace($1, '\'::text, '\\'::text), 'escape'::text)), 0) AND id = $1
UNION ALL SELECT machine, command, false FROM folio_pending WHERE id = $1
LIMIT 1
