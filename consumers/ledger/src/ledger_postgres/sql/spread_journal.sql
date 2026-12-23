-- Receipts beside '<account>-early' and '<account>-late' in the journal's key,
-- so that those two message IDs are on different pages of its index. The key is
-- a number from 0 to 255 that follows from the ID, and then the ID. Of $2 IDs
-- before, between and after the two, these are the ones with a number of
-- theirs. Shire stores the ID of a submission behind the prefix 'input:'.
INSERT INTO ledger.shire_journal
  (id, owner, machine, command, moment, result, detail, trace)
SELECT made.id, '', '', '', 0, 'ok', '', 'null'
FROM (
  SELECT 'input:' || $1::text || place || n AS id
  FROM generate_series(1, $2::integer) AS n, unnest(ARRAY['-a', '-k', '-z']) AS place
) AS made
WHERE get_byte(sha256(convert_to(made.id, 'UTF8')), 0) IN (
  get_byte(sha256(convert_to('input:' || $1 || '-early', 'UTF8')), 0),
  get_byte(sha256(convert_to('input:' || $1 || '-late', 'UTF8')), 0))
