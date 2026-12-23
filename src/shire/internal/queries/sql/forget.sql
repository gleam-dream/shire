-- Delete erased receipts of at least this age. Their IDs are new again.
WITH batch AS (
  SELECT digest FROM shire_erased
  WHERE recorded_at < statement_timestamp() - $1::bigint::float8 * interval '1 millisecond'
  LIMIT $2 FOR UPDATE SKIP LOCKED
)
DELETE FROM shire_erased e USING batch WHERE e.digest = batch.digest
