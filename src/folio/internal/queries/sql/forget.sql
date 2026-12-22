-- Delete the oldest erased receipts of at least this age. Their IDs are new
-- again.
WITH batch AS (
  SELECT id FROM folio_journal
  WHERE result = 'erased'
    AND recorded_at < statement_timestamp() - $1::bigint::float8 * interval '1 millisecond'
  ORDER BY recorded_at LIMIT $2 FOR UPDATE SKIP LOCKED
)
DELETE FROM folio_journal j USING batch WHERE j.id = batch.id
