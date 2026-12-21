-- Receipts that sort between '<account>-early' and '<account>-late': $2 of
-- them, so that those two message IDs are on different pages of the journal's
-- index. Folio stores the ID of a submission behind the prefix 'input:'.
INSERT INTO ledger.folio_journal
  (id, owner, machine, command, moment, result, detail, trace)
SELECT 'input:' || $1::text || '-k' || n, '', '', '', 0, 'ok', '', 'null'
FROM generate_series(1, $2::integer) AS n
