-- The slow part of adopting an installation of 0.1, ahead of its `adopt` file
-- and without that file's limit. OPERATIONS.md says when; `scripts/migrations`
-- runs it. It is written for the schema `legacy`. The file replaces the
-- journal's key by the index `folio_journal_key`; until then 0.1 finds its own
-- key. The last four statements copy what older turns owed; the file adds what
-- was owed since, and drops the index that finds it.
SET statement_timeout = 0;
ALTER TABLE legacy.folio_journal
  ADD COLUMN IF NOT EXISTS recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  ADD COLUMN IF NOT EXISTS shard smallint NOT NULL GENERATED ALWAYS AS (
    get_byte(sha256(decode(replace(id, '\'::text, '\\'::text), 'escape'::text)), 0)) STORED;
CREATE UNIQUE INDEX IF NOT EXISTS folio_journal_key ON legacy.folio_journal (shard, id);
CREATE INDEX IF NOT EXISTS folio_trace_age
  ON legacy.folio_journal (recorded_at, id) WHERE trace::text <> 'null';
CREATE INDEX IF NOT EXISTS folio_owing ON legacy.folio_journal (id) WHERE result = 'owe';
CREATE TABLE IF NOT EXISTS legacy.folio_obligations (
  id text COLLATE "C" PRIMARY KEY, owner text COLLATE "C" NOT NULL,
  asker text COLLATE "C", turn text COLLATE "C", result text, detail text,
  reply text COLLATE "C",
  CONSTRAINT folio_settled_whole CHECK (num_nulls(turn, result, detail) IN (0, 3)));
CREATE INDEX IF NOT EXISTS folio_owed ON legacy.folio_obligations (owner) WHERE turn IS NULL;
INSERT INTO legacy.folio_obligations (id, owner)
  SELECT id, owner FROM legacy.folio_journal WHERE result = 'owe'
  ON CONFLICT (id) DO NOTHING;
