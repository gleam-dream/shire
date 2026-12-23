-- The requests of an outlet that were delivered and have no answer here, neither
-- the receipt of its turn nor the digest of an erased one. The ID of that turn is
-- `$4`, the request's, and `:reply`. An outlet that asks for no answer has none
-- that is missing, nor has what it delivered before its first link.
SELECT j.id FROM folio_journal j
WHERE j.shard BETWEEN $2 AND $3 AND j.machine = $1
  AND EXISTS (SELECT FROM folio_links l WHERE l.event = '' AND l.name = $1 AND l.asks
    AND l.since <= j.moment)
  AND NOT EXISTS (SELECT FROM folio_journal r
    WHERE r.shard = get_byte(sha256(decode(replace($4 || j.id || ':reply', '\'::text, '\\'::text), 'escape'::text)), 0)
      AND r.id = $4 || j.id || ':reply')
  AND NOT EXISTS (SELECT FROM folio_erased e
    WHERE e.digest = encode(sha256(convert_to($4 || j.id || ':reply', 'UTF8'::name)), 'hex'::text))
ORDER BY j.shard, j.id
