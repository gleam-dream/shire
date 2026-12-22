-- An item of the line `$1` that comes before the place `$2` in it.
SELECT id FROM folio_pending WHERE line = $1 AND place < $2 ORDER BY place LIMIT 1
