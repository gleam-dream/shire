//// The text of every migration file, whole. A template is frozen once a
//// release of Folio has carried it: applications hold copies that Cigogne
//// checks by digest. When one of these tests fails, restore the template; a
//// change to Folio's tables is a new engine version with a file of its own.

import folio/migration
import gleam/list
import gleam/string

const first =
  "--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
CREATE SCHEMA IF NOT EXISTS \"loans\";
CREATE TABLE \"loans\".folio_journal (
  id text COLLATE \"C\" PRIMARY KEY, owner text NOT NULL, machine text NOT NULL,
  command text NOT NULL, moment bigint NOT NULL, result text NOT NULL,
  detail text NOT NULL, trace json NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp());
CREATE INDEX folio_trace_age
  ON \"loans\".folio_journal (recorded_at, id) WHERE trace::text <> 'null';
CREATE TABLE \"loans\".folio_instances (
  owner text COLLATE \"C\" PRIMARY KEY, revision bigint NOT NULL,
  turn text COLLATE \"C\" CONSTRAINT folio_turn_recorded
    REFERENCES \"loans\".folio_journal (id) DEFERRABLE INITIALLY DEFERRED);
CREATE TABLE \"loans\".folio_pending (
  id text COLLATE \"C\" PRIMARY KEY, due bigint NOT NULL,
  machine text COLLATE \"C\" NOT NULL, command text COLLATE \"C\" NOT NULL,
  slot text COLLATE \"C\" UNIQUE, available bigint NOT NULL DEFAULT 0,
  failures integer NOT NULL DEFAULT 0, paused boolean NOT NULL DEFAULT false,
  reason text NOT NULL DEFAULT '');
CREATE INDEX folio_ready ON \"loans\".folio_pending (due, id);
CREATE TABLE \"loans\".folio_formats (
  workflow text COLLATE \"C\" PRIMARY KEY, revision integer NOT NULL, shape text NOT NULL);
CREATE VIEW \"loans\".folio_engine_4 AS SELECT 4 AS engine;
CREATE VIEW \"loans\".folio_revision_0 AS SELECT true AS released;
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
DROP VIEW \"loans\".folio_engine_4, \"loans\".folio_revision_0;
DO $folio$ BEGIN
  IF EXISTS (SELECT FROM \"loans\".folio_journal) OR EXISTS (SELECT FROM \"loans\".folio_pending) THEN
    RAISE EXCEPTION 'the schema holds Folio receipts or pending work';
  END IF;
END $folio$;
DROP TABLE \"loans\".folio_instances, \"loans\".folio_pending, \"loans\".folio_journal, \"loans\".folio_formats;
--- migration:end
"

const adoption =
  "--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
LOCK TABLE \"loans\".folio_versions IN ACCESS EXCLUSIVE MODE;
ALTER TABLE \"loans\".folio_journal
  ADD COLUMN IF NOT EXISTS recorded_at timestamptz NOT NULL DEFAULT statement_timestamp();
CREATE INDEX IF NOT EXISTS folio_trace_age
  ON \"loans\".folio_journal (recorded_at, id) WHERE trace::text <> 'null';
ALTER TABLE \"loans\".folio_pending
  ADD COLUMN IF NOT EXISTS available bigint NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS failures integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS paused boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS reason text NOT NULL DEFAULT '';
ALTER TABLE \"loans\".folio_instances ADD COLUMN turn text COLLATE \"C\"
  CONSTRAINT folio_turn_recorded
    REFERENCES \"loans\".folio_journal (id) DEFERRABLE INITIALLY DEFERRED;
INSERT INTO \"loans\".folio_versions (resource, shape) VALUES
  ('engine:delivery', '2'), ('engine:retention', '1'), ('engine:turn', '1')
  ON CONFLICT (resource) DO NOTHING;
CREATE TABLE \"loans\".folio_formats (
  workflow text COLLATE \"C\" PRIMARY KEY, revision integer NOT NULL, shape text NOT NULL);
INSERT INTO \"loans\".folio_formats (workflow, revision, shape)
  SELECT substr(resource, 9), 0, shape FROM \"loans\".folio_versions
  WHERE starts_with(resource, 'machine:');
CREATE VIEW \"loans\".folio_engine_4 AS SELECT 4 AS engine;
CREATE VIEW \"loans\".folio_revision_0 AS SELECT true AS released;
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
DROP VIEW \"loans\".folio_engine_4, \"loans\".folio_revision_0;
DROP TABLE \"loans\".folio_formats;
ALTER TABLE \"loans\".folio_instances DROP COLUMN turn;
DELETE FROM \"loans\".folio_versions WHERE resource = 'engine:turn';
--- migration:end
"

const release =
  "--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
ALTER VIEW \"loans\".folio_revision_6 RENAME TO folio_revision_7;
-- Add this release's changes below.
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
ALTER VIEW \"loans\".folio_revision_7 RENAME TO folio_revision_6;
-- Undo them below.
--- migration:end
"

pub fn first_file_test() {
  let assert Ok(#("folio_loans_4", text)) = migration.file(["loans"])
  assert text == first
}

pub fn adoption_file_test() {
  let assert Ok(#("folio_loans_4", text)) = migration.file(["loans", "adopt"])
  assert text == adoption
}

pub fn release_file_test() {
  let assert Ok(#("release_loans_7", text)) = migration.file(["loans", "7"])
  assert text == release
}

/// The names are those a context may have, reserved SQL words included.
pub fn schema_name_test() {
  let longest = string.repeat("a", 40)
  list.each(["order", "a1_b", longest], fn(name) {
    let assert Ok(#(step, text)) = migration.file([name])
    assert step == "folio_" <> name <> "_4"
    assert text == string.replace(first, "\"loans\"", "\"" <> name <> "\"")
  })
  list.each(
    [
      "",
      "Loans",
      "1loans",
      "lo-ans",
      "lo ans",
      "lo\"ans",
      "é",
      "public",
      "information_schema",
      "pg_loans",
      "folio_loans",
      longest <> "a",
    ],
    fn(name) {
      let assert Error(reason) = migration.file([name])
      assert string.contains(reason, "is not a context name")
      let assert Error(_) = migration.file([name, "adopt"])
      let assert Error(_) = migration.file([name, "1"])
    },
  )
}

pub fn revision_test() {
  let assert Ok(#("release_loans_1", _)) = migration.file(["loans", "1"])
  let assert Ok(#("release_loans_2147483647", _)) =
    migration.file(["loans", "2147483647"])
  list.each(
    ["0", "-1", "+1", "01", "1.0", "one", "", "Adopt", "2147483648"],
    fn(revision) {
      let assert Error(reason) = migration.file(["loans", revision])
      assert string.contains(reason, "is not a revision")
    },
  )
}

pub fn usage_test() {
  let assert Error(usage) = migration.file([])
  assert string.starts_with(usage, "Usage: ")
  assert migration.file(["loans", "1", "2"]) == Error(usage)
}
