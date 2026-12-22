WITH batch AS (
  SELECT shard, id FROM folio_journal
  WHERE trace::text <> 'null'
    AND recorded_at < statement_timestamp() - $1::bigint::float8 * interval '1 millisecond'
  ORDER BY recorded_at, id LIMIT $2 FOR UPDATE SKIP LOCKED
)
UPDATE folio_journal j SET trace = 'null'::json FROM batch
WHERE j.shard = batch.shard AND j.id = batch.id
