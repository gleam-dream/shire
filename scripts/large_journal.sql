-- The slow part of adopting an installation of 0.1, ahead of its `adopt` file
-- and without that file's limit. OPERATIONS.md says when; `scripts/migrations`
-- runs it. It is written for the schema `legacy`.
SET statement_timeout = 0;
ALTER TABLE legacy.folio_journal
  ADD COLUMN IF NOT EXISTS recorded_at timestamptz NOT NULL DEFAULT statement_timestamp();
CREATE INDEX IF NOT EXISTS folio_trace_age
  ON legacy.folio_journal (recorded_at, id) WHERE trace::text <> 'null';
