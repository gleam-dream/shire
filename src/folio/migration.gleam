//// Writes the migrations of one context's schema, as complete Cigogne files
//// in the application's `priv/migrations`. It opens no database.
////
//// ```sh
//// gleam run -m folio/migration -- loans         # a new installation
//// gleam run -m folio/migration -- loans adopt   # the same over an older Folio
//// gleam run -m folio/migration -- loans 7       # a release, revision 6 to 7
//// ```
////
//// Apply the first two as they are. Add a release's own changes under the
//// marked lines, below the rename: turns wait for the rename, and the two
//// timeouts bound that wait.

import folio/context
import gleam/bool
import gleam/int
import gleam/io
import gleam/result
import gleam/string

// The templates of engine 4. A template never changes once a release of
// Folio has carried it: `test/migration_test.gleam` holds each file whole.

// Each statement must see what the turns it waited for have committed, also in
// a database that defaults to one snapshot for the whole transaction.
const bounds =
  "SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
"

const first_up =
  "CREATE SCHEMA IF NOT EXISTS {schema};
CREATE TABLE {schema}.folio_journal (
  id text COLLATE \"C\" PRIMARY KEY, owner text NOT NULL, machine text NOT NULL,
  command text NOT NULL, moment bigint NOT NULL, result text NOT NULL,
  detail text NOT NULL, trace json NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp());
CREATE INDEX folio_trace_age
  ON {schema}.folio_journal (recorded_at, id) WHERE trace::text <> 'null';
CREATE TABLE {schema}.folio_instances (
  owner text COLLATE \"C\" PRIMARY KEY, revision bigint NOT NULL,
  turn text COLLATE \"C\" CONSTRAINT folio_turn_recorded
    REFERENCES {schema}.folio_journal (id) DEFERRABLE INITIALLY DEFERRED);
CREATE TABLE {schema}.folio_pending (
  id text COLLATE \"C\" PRIMARY KEY, due bigint NOT NULL,
  machine text COLLATE \"C\" NOT NULL, command text COLLATE \"C\" NOT NULL,
  slot text COLLATE \"C\" UNIQUE, available bigint NOT NULL DEFAULT 0,
  failures integer NOT NULL DEFAULT 0, paused boolean NOT NULL DEFAULT false,
  reason text NOT NULL DEFAULT '');
CREATE INDEX folio_ready ON {schema}.folio_pending (due, id);
CREATE TABLE {schema}.folio_formats (
  workflow text COLLATE \"C\" PRIMARY KEY, revision integer NOT NULL, shape text NOT NULL);
CREATE VIEW {schema}.folio_engine_4 AS SELECT 4 AS engine;
CREATE VIEW {schema}.folio_revision_0 AS SELECT true AS released;
"

// Dropping the views waits for the turns in flight, which read them, so the
// check after it sees what they committed.
const first_down =
  "DROP VIEW {schema}.folio_engine_4, {schema}.folio_revision_0;
DO $folio$ BEGIN
  IF EXISTS (SELECT FROM {schema}.folio_journal) OR EXISTS (SELECT FROM {schema}.folio_pending) THEN
    RAISE EXCEPTION 'the schema holds Folio receipts or pending work';
  END IF;
END $folio$;
DROP TABLE {schema}.folio_instances, {schema}.folio_pending, {schema}.folio_journal, {schema}.folio_formats;
"

// The lock keeps out the older engines that read their fence from this table.
// It stays, for them only: the engine it now names is one they do not know.
const adopt_up =
  "LOCK TABLE {schema}.folio_versions IN ACCESS EXCLUSIVE MODE;
ALTER TABLE {schema}.folio_journal
  ADD COLUMN IF NOT EXISTS recorded_at timestamptz NOT NULL DEFAULT statement_timestamp();
CREATE INDEX IF NOT EXISTS folio_trace_age
  ON {schema}.folio_journal (recorded_at, id) WHERE trace::text <> 'null';
ALTER TABLE {schema}.folio_pending
  ADD COLUMN IF NOT EXISTS available bigint NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS failures integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS paused boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS reason text NOT NULL DEFAULT '';
ALTER TABLE {schema}.folio_instances ADD COLUMN turn text COLLATE \"C\"
  CONSTRAINT folio_turn_recorded
    REFERENCES {schema}.folio_journal (id) DEFERRABLE INITIALLY DEFERRED;
INSERT INTO {schema}.folio_versions (resource, shape) VALUES
  ('engine:delivery', '2'), ('engine:retention', '1'), ('engine:turn', '1')
  ON CONFLICT (resource) DO NOTHING;
CREATE TABLE {schema}.folio_formats (
  workflow text COLLATE \"C\" PRIMARY KEY, revision integer NOT NULL, shape text NOT NULL);
INSERT INTO {schema}.folio_formats (workflow, revision, shape)
  SELECT substr(resource, 9), 0, shape FROM {schema}.folio_versions
  WHERE starts_with(resource, 'machine:');
CREATE VIEW {schema}.folio_engine_4 AS SELECT 4 AS engine;
CREATE VIEW {schema}.folio_revision_0 AS SELECT true AS released;
"

const adopt_down =
  "DROP VIEW {schema}.folio_engine_4, {schema}.folio_revision_0;
DROP TABLE {schema}.folio_formats;
ALTER TABLE {schema}.folio_instances DROP COLUMN turn;
DELETE FROM {schema}.folio_versions WHERE resource = 'engine:turn';
"

const release_up =
  "ALTER VIEW {schema}.folio_revision_{old} RENAME TO folio_revision_{new};
-- Add this release's changes below.
"

const release_down =
  "ALTER VIEW {schema}.folio_revision_{new} RENAME TO folio_revision_{old};
-- Undo them below.
"

const usage =
  "Usage: gleam run -m folio/migration -- <schema> [adopt | <revision>]"

/// The migration that the command's arguments ask for, as its name and text,
/// or why there is none.
pub fn file(arguments: List(String)) -> Result(#(String, String), String) {
  case arguments {
    [schema] -> {
      use Nil <- result.map(context_name(schema))
      #(installs(schema), migration(first_up, first_down, schema))
    }
    [schema, "adopt"] -> {
      use Nil <- result.map(context_name(schema))
      #(installs(schema), migration(adopt_up, adopt_down, schema))
    }
    [schema, revision] -> {
      use Nil <- result.try(context_name(schema))
      use new <- result.map(released(revision))
      let numbered = fn(template) {
        template
        |> string.replace("{old}", int.to_string(new - 1))
        |> string.replace("{new}", revision)
      }
      #(
        "release_" <> schema <> "_" <> revision,
        migration(numbered(release_up), numbered(release_down), schema),
      )
    }
    _ -> Error(usage)
  }
}

/// A new installation and an adoption are the same step: a schema has one.
fn installs(schema: String) -> String {
  "folio_" <> schema <> "_4"
}

fn migration(up: String, down: String, schema: String) -> String {
  {
    "--- migration:up\n"
    <> bounds
    <> up
    <> "--- migration:down\n"
    <> bounds
    <> down
    <> "--- migration:end\n"
  }
  |> string.replace("{schema}", "\"" <> schema <> "\"")
}

/// A context's name is its schema's name, and `context.build` reads it before
/// it asks for workflows.
fn context_name(schema: String) -> Result(Nil, String) {
  case context.new(schema) |> context.build {
    Error(context.InvalidName(_)) ->
      Error(
        "\""
        <> schema
        <> "\" is not a context name: use 1 to 40 of a-z, 0-9 and _, starting with a letter and not with pg_ or folio_",
      )
    _ -> Ok(Nil)
  }
}

/// A revision from 1 that fits its column, written as Folio writes it.
fn released(revision: String) -> Result(Int, String) {
  let refusal = "\"" <> revision <> "\" is not a revision: use a number from 1"
  use number <- result.try(int.parse(revision) |> result.replace_error(refusal))
  use <- bool.guard(
    number < 1 || number > 2_147_483_647 || int.to_string(number) != revision,
    Error(refusal),
  )
  Ok(number)
}

@external(erlang, "folio_migration_ffi", "arguments")
fn arguments() -> List(String)

/// Write a migration stamped with the present time, unless one of this name
/// exists. The result is its path.
@external(erlang, "folio_migration_ffi", "write")
fn write(name: String, text: String) -> Result(String, String)

@external(erlang, "folio_migration_ffi", "fail")
fn fail(reason: String) -> Nil

pub fn main() -> Nil {
  let written = {
    use #(name, text) <- result.try(file(arguments()))
    write(name, text)
  }
  case written {
    Ok(path) -> io.println("Wrote " <> path)
    Error(reason) -> fail(reason)
  }
}
