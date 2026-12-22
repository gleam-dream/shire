//// Writes the migrations of one context's schema, as complete Cigogne files
//// in the application's `priv/migrations`, and checks that every file there
//// says what it does to running code. It opens no database.
////
//// ```sh
//// gleam run -m folio/migration -- loans         # a new installation
//// gleam run -m folio/migration -- loans adopt   # the same over an older Folio
//// gleam run -m folio/migration -- loans upgrade # the second file alone
//// gleam run -m folio/migration -- loans 7       # a release, revision 6 to 7
//// gleam run -m folio/migration -- loans beside notes   # running code goes on
//// gleam run -m folio/migration -- check         # every file, for CI
//// ```
////
//// A new installation and an adoption are two files: Folio's tables as engine 4
//// has them, and the step to engine 5. An installation that has the first gets
//// the second with `upgrade`. Apply them as they are.
////
//// Add a release's own changes under the marked lines, below the rename: turns
//// wait for the rename, and the timeouts bound that wait, also if the host that
//// applies the file vanishes in it. A file beside running code needs a reason in
//// its first line, for whoever reviews it.

import folio/context
import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string

// The templates up to engine 5. A template never changes once a release of
// Folio has carried it: `test/migration_test.gleam` holds each file whole.

const up_guard = "--- migration:up"

const down_guard = "--- migration:down"

const end_guard = "--- migration:end"

// Each statement must see what the turns it waited for have committed, also in
// a database that defaults to one snapshot for the whole transaction.
const bounds =
  "SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
"

const first_up =
  "CREATE SCHEMA IF NOT EXISTS {schema};
CREATE TABLE {schema}.folio_journal (
  id text COLLATE \"C\" NOT NULL, owner text NOT NULL, machine text NOT NULL,
  command text NOT NULL, moment bigint NOT NULL, result text NOT NULL,
  detail text NOT NULL, trace json NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  shard smallint NOT NULL GENERATED ALWAYS AS (
    get_byte(sha256(decode(replace(id, '\\'::text, '\\\\'::text), 'escape'::text)), 0)) STORED,
  PRIMARY KEY (shard, id));
CREATE INDEX folio_trace_age
  ON {schema}.folio_journal (recorded_at, id) WHERE trace::text <> 'null';
CREATE TABLE {schema}.folio_instances (
  owner text COLLATE \"C\" PRIMARY KEY, revision bigint NOT NULL,
  turn text COLLATE \"C\");
CREATE FUNCTION {schema}.folio_recorded() RETURNS trigger LANGUAGE plpgsql AS $folio$ BEGIN
  IF NEW.turn IS NOT NULL AND NOT EXISTS (SELECT FROM {schema}.folio_journal
    WHERE shard = get_byte(sha256(decode(replace(NEW.turn, '\\'::text, '\\\\'::text), 'escape'::text)), 0)
      AND id = NEW.turn) THEN
    RAISE EXCEPTION 'the turn has no receipt' USING ERRCODE = 'foreign_key_violation',
      CONSTRAINT = 'folio_turn_recorded', DETAIL = NEW.turn; END IF; RETURN NULL; END $folio$;
CREATE CONSTRAINT TRIGGER folio_turn_recorded AFTER INSERT OR UPDATE ON {schema}.folio_instances
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION {schema}.folio_recorded();
CREATE TABLE {schema}.folio_erased (
  digest text COLLATE \"C\" PRIMARY KEY, recorded_at timestamptz NOT NULL);
CREATE TABLE {schema}.folio_pending (
  id text COLLATE \"C\" PRIMARY KEY, due bigint NOT NULL,
  machine text COLLATE \"C\" NOT NULL, command text COLLATE \"C\" NOT NULL,
  slot text COLLATE \"C\" UNIQUE, available bigint NOT NULL DEFAULT 0,
  failures integer NOT NULL DEFAULT 0, paused boolean NOT NULL DEFAULT false,
  reason text NOT NULL DEFAULT '');
CREATE INDEX folio_ready ON {schema}.folio_pending (due, id);
CREATE TABLE {schema}.folio_formats (
  workflow text COLLATE \"C\" PRIMARY KEY, revision integer NOT NULL, shape text NOT NULL);
CREATE TABLE {schema}.folio_obligations (
  id text COLLATE \"C\" PRIMARY KEY, owner text COLLATE \"C\" NOT NULL,
  asker text COLLATE \"C\", turn text COLLATE \"C\", result text, detail text,
  reply text COLLATE \"C\",
  CONSTRAINT folio_settled_whole CHECK (num_nulls(turn, result, detail) IN (0, 3)));
CREATE INDEX folio_owed ON {schema}.folio_obligations (owner) WHERE turn IS NULL;
CREATE TABLE {schema}.folio_deployment (
  one boolean PRIMARY KEY CHECK (one), id text NOT NULL, copy text);
CREATE VIEW {schema}.folio_engine_4 AS SELECT 4 AS engine;
CREATE VIEW {schema}.folio_revision_0 AS SELECT true AS released;
"

// Dropping the views waits for the turns in flight, which read them, so the
// check after it sees what they committed.
const first_down =
  "DROP VIEW {schema}.folio_engine_4, {schema}.folio_revision_0;
DO $folio$ BEGIN
  IF EXISTS (SELECT FROM {schema}.folio_journal) OR EXISTS (SELECT FROM {schema}.folio_erased)
    OR EXISTS (SELECT FROM {schema}.folio_pending) THEN
    RAISE EXCEPTION 'the schema holds Folio receipts or pending work';
  END IF;
END $folio$;
DROP TABLE {schema}.folio_instances, {schema}.folio_pending, {schema}.folio_journal, {schema}.folio_formats,
  {schema}.folio_erased, {schema}.folio_obligations, {schema}.folio_deployment;
DROP FUNCTION {schema}.folio_recorded();
"

// The lock keeps out the older engines that read their fence from this table.
// It stays, for them only: the engine it now names is one they do not know.
// What `IF NOT EXISTS` and `ON CONFLICT` pass over ran ahead of the file.
const adopt_up =
  "LOCK TABLE {schema}.folio_versions IN ACCESS EXCLUSIVE MODE;
ALTER TABLE {schema}.folio_journal
  ADD COLUMN IF NOT EXISTS recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  ADD COLUMN IF NOT EXISTS shard smallint NOT NULL GENERATED ALWAYS AS (
    get_byte(sha256(decode(replace(id, '\\'::text, '\\\\'::text), 'escape'::text)), 0)) STORED;
CREATE UNIQUE INDEX IF NOT EXISTS folio_journal_key ON {schema}.folio_journal (shard, id);
ALTER TABLE {schema}.folio_journal DROP CONSTRAINT folio_journal_pkey,
  ADD CONSTRAINT folio_journal_pkey PRIMARY KEY USING INDEX folio_journal_key;
CREATE INDEX IF NOT EXISTS folio_trace_age
  ON {schema}.folio_journal (recorded_at, id) WHERE trace::text <> 'null';
ALTER TABLE {schema}.folio_pending
  ADD COLUMN IF NOT EXISTS available bigint NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS failures integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS paused boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS reason text NOT NULL DEFAULT '';
ALTER TABLE {schema}.folio_instances ADD COLUMN turn text COLLATE \"C\";
CREATE FUNCTION {schema}.folio_recorded() RETURNS trigger LANGUAGE plpgsql AS $folio$ BEGIN
  IF NEW.turn IS NOT NULL AND NOT EXISTS (SELECT FROM {schema}.folio_journal
    WHERE shard = get_byte(sha256(decode(replace(NEW.turn, '\\'::text, '\\\\'::text), 'escape'::text)), 0)
      AND id = NEW.turn) THEN
    RAISE EXCEPTION 'the turn has no receipt' USING ERRCODE = 'foreign_key_violation',
      CONSTRAINT = 'folio_turn_recorded', DETAIL = NEW.turn; END IF; RETURN NULL; END $folio$;
CREATE CONSTRAINT TRIGGER folio_turn_recorded AFTER INSERT OR UPDATE ON {schema}.folio_instances
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION {schema}.folio_recorded();
CREATE TABLE {schema}.folio_erased (
  digest text COLLATE \"C\" PRIMARY KEY, recorded_at timestamptz NOT NULL);
INSERT INTO {schema}.folio_versions (resource, shape) VALUES
  ('engine:delivery', '2'), ('engine:retention', '1'), ('engine:turn', '1')
  ON CONFLICT (resource) DO NOTHING;
CREATE TABLE {schema}.folio_formats (
  workflow text COLLATE \"C\" PRIMARY KEY, revision integer NOT NULL, shape text NOT NULL);
INSERT INTO {schema}.folio_formats (workflow, revision, shape)
  SELECT substr(resource, 9), 0, shape FROM {schema}.folio_versions
  WHERE starts_with(resource, 'machine:');
CREATE TABLE IF NOT EXISTS {schema}.folio_obligations (
  id text COLLATE \"C\" PRIMARY KEY, owner text COLLATE \"C\" NOT NULL,
  asker text COLLATE \"C\", turn text COLLATE \"C\", result text, detail text,
  reply text COLLATE \"C\",
  CONSTRAINT folio_settled_whole CHECK (num_nulls(turn, result, detail) IN (0, 3)));
CREATE INDEX IF NOT EXISTS folio_owed ON {schema}.folio_obligations (owner) WHERE turn IS NULL;
CREATE INDEX IF NOT EXISTS folio_owing ON {schema}.folio_journal (id) WHERE result = 'owe';
INSERT INTO {schema}.folio_obligations (id, owner)
  SELECT id, owner FROM {schema}.folio_journal WHERE result = 'owe'
  ON CONFLICT (id) DO NOTHING;
DROP INDEX {schema}.folio_owing;
CREATE TABLE {schema}.folio_deployment (
  one boolean PRIMARY KEY CHECK (one), id text NOT NULL, copy text);
CREATE VIEW {schema}.folio_engine_4 AS SELECT 4 AS engine;
CREATE VIEW {schema}.folio_revision_0 AS SELECT true AS released;
"

const adopt_down =
  "DROP VIEW {schema}.folio_engine_4, {schema}.folio_revision_0;
DROP TABLE {schema}.folio_formats, {schema}.folio_erased, {schema}.folio_obligations, {schema}.folio_deployment;
DROP TRIGGER folio_turn_recorded ON {schema}.folio_instances;
DROP FUNCTION {schema}.folio_recorded();
ALTER TABLE {schema}.folio_instances DROP COLUMN turn;
CREATE UNIQUE INDEX IF NOT EXISTS folio_journal_key ON {schema}.folio_journal (id);
ALTER TABLE {schema}.folio_journal DROP COLUMN shard,
  ADD CONSTRAINT folio_journal_pkey PRIMARY KEY USING INDEX folio_journal_key;
DELETE FROM {schema}.folio_versions WHERE resource = 'engine:turn';
"

// The rename keeps out the older engine, and waits for its turns in flight.
const upgrade_up =
  "ALTER VIEW {schema}.folio_engine_4 RENAME TO folio_engine_5;
CREATE TABLE {schema}.folio_subscriptions (
  event text COLLATE \"C\" NOT NULL, subscriber text COLLATE \"C\" NOT NULL,
  names text[] COLLATE \"C\" NOT NULL, listener text COLLATE \"C\" NOT NULL,
  since bigint NOT NULL, ended bigint,
  PRIMARY KEY (event, subscriber));
ALTER TABLE {schema}.folio_pending
  ADD COLUMN line text COLLATE \"C\", ADD COLUMN place integer NOT NULL DEFAULT 0,
  ADD COLUMN depth integer NOT NULL DEFAULT 0;
CREATE INDEX folio_line ON {schema}.folio_pending (line, place) WHERE line IS NOT NULL;
"

// The older engine copies no event, so its listeners would miss what follows,
// and it takes the messages of a line in any order.
const upgrade_down =
  "ALTER VIEW {schema}.folio_engine_5 RENAME TO folio_engine_4;
DO $folio$ BEGIN
  IF EXISTS (SELECT FROM {schema}.folio_subscriptions) THEN
    RAISE EXCEPTION 'the schema holds subscriptions to its events';
  END IF;
  IF EXISTS (SELECT FROM {schema}.folio_pending WHERE place > 0) THEN
    RAISE EXCEPTION 'the queue holds messages that keep their order';
  END IF;
END $folio$;
DROP TABLE {schema}.folio_subscriptions;
DROP INDEX {schema}.folio_line;
ALTER TABLE {schema}.folio_pending DROP COLUMN line, DROP COLUMN place, DROP COLUMN depth;
"

const release_up =
  "ALTER VIEW {schema}.folio_revision_{old} RENAME TO folio_revision_{new};
-- Add this release's changes below.
"

const release_down =
  "ALTER VIEW {schema}.folio_revision_{new} RENAME TO folio_revision_{old};
-- Undo them below.
"

const beside_mark = "-- folio:beside"

// The file is refused while this stands in it.
const no_reason = "<why the code that runs now may go on beside this file>"

const beside_up =
  "-- Add the changes below.
"

const beside_down =
  "-- Undo them below.
"

const usage =
  "Usage: gleam run -m folio/migration -- <schema> [adopt | upgrade | <revision> | beside <name>]
       gleam run -m folio/migration -- check"

/// The migration that the command's arguments ask for, as its name and text,
/// or why there is none.
pub fn file(arguments: List(String)) -> Result(#(String, String), String) {
  case arguments {
    ["check", ..] ->
      Error(
        "\"check\" is a word of this command, and it writes no files for a context of that name",
      )
    [schema] -> {
      use Nil <- result.map(context_name(schema))
      #(installs(schema), migration(first_up, first_down, schema))
    }
    [schema, "adopt"] -> {
      use Nil <- result.map(context_name(schema))
      #(installs(schema), migration(adopt_up, adopt_down, schema))
    }
    [schema, "upgrade"] -> {
      use Nil <- result.map(context_name(schema))
      #(upgrades(schema), migration(upgrade_up, upgrade_down, schema))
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
    [schema, "beside", name] -> {
      use Nil <- result.try(context_name(schema))
      use Nil <- result.map(file_name(name))
      let text = migration(beside_up, beside_down, schema)
      let head =
        up_guard
        <> "\n"
        <> beside_mark
        <> " "
        <> no_reason
        <> "\n-- If it may not, write a release instead.\n"
      #(
        "beside_" <> schema <> "_" <> name,
        string.replace(text, up_guard <> "\n", head),
      )
    }
    _ -> Error(usage)
  }
}

fn file_name(name: String) -> Result(Nil, String) {
  let known = string.to_graphemes("abcdefghijklmnopqrstuvwxyz0123456789_")
  let letters = string.to_graphemes(name)
  case letters != [] && list.all(letters, list.contains(known, _)) {
    True -> Ok(Nil)
    False ->
      Error("\"" <> name <> "\" is not a name for a file: use a-z, 0-9 and _")
  }
}

// --- The check ---------------------------------------------------------------

type Step {
  /// Folio's tables as engine 4 has them, at revision 0.
  Creates(schema: String)
  /// Those tables as this engine has them.
  Upgrades(schema: String)
  Moves(schema: String, revision: Int)
  Beside(reason: String)
}

/// Check an application's migrations, each given by its file name and text.
/// Each is a file with Folio's tables or their upgrade as this module writes
/// it, a release to the next revision, or a file that says why running code may
/// go on beside it. The answer says what was found, or each file that is wrong
/// and why.
///
/// It reads the files as Cigogne does, and only Cigogne's: a name
/// `<14 digits>-<name>.sql`, and the three `--- migration:` lines.
pub fn check(files: List(#(String, String))) -> Result(String, String) {
  let #(reached, found, problems) =
    files
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.fold(#([], [], []), fn(seen, file) {
      let #(reached, found, problems) = seen
      let #(name, text) = file
      case step(name, text, reached, found) {
        Ok(step) -> {
          let reached = case step {
            Creates(schema) -> list.key_set(reached, schema, 0)
            Moves(schema, revision) -> list.key_set(reached, schema, revision)
            Upgrades(_) | Beside(_) -> reached
          }
          #(reached, [#(name, step), ..found], problems)
        }
        Error(problem) -> #(reached, found, [
          name <> ": " <> problem,
          ..problems
        ])
      }
    })
  let behind = list.find(reached, fn(at) { !upgraded(at.0, found) })
  case problems, reached, behind {
    [_, ..], _, _ -> Error(string.join(list.reverse(problems), "\n"))
    [], _, Ok(#(schema, _)) ->
      Error(
        "No file brings Folio's tables in \""
        <> schema
        <> "\" to this version of Folio. Write it: gleam run -m folio/migration -- "
        <> schema
        <> " upgrade",
      )
    [], [], _ ->
      Error(
        "There is no file that creates Folio's tables in priv/migrations, so there is nothing to check",
      )
    [], _, _ -> Ok(summary(list.sort(reached, by_schema), list.reverse(found)))
  }
}

fn upgraded(schema: String, found: List(#(String, Step))) -> Bool {
  list.any(found, fn(file) { file.1 == Upgrades(schema) })
}

fn by_schema(a: #(String, Int), b: #(String, Int)) {
  string.compare(a.0, b.0)
}

fn summary(
  reached: List(#(String, Int)),
  found: List(#(String, Step)),
) -> String {
  let beside =
    list.filter_map(found, fn(file) {
      case file.1 {
        Beside(reason) ->
          Ok(file.0 <> " goes on beside running code: " <> reason)
        _ -> Error(Nil)
      }
    })
  let releases =
    list.count(found, fn(file) {
      case file.1 {
        Moves(..) -> True
        _ -> False
      }
    })
  let schemas =
    list.map(reached, fn(schema) {
      schema.0 <> " is at revision " <> int.to_string(schema.1)
    })
  let counted =
    "Checked "
    <> int.to_string(list.length(found))
    <> " files in priv/migrations. Schemas: "
    <> int.to_string(list.length(reached))
    <> ", releases: "
    <> int.to_string(releases)
    <> ", files beside running code: "
    <> int.to_string(list.length(beside))
  string.join([counted, ..list.append(schemas, beside)], "\n  ")
}

/// What one file does, after files that left the schemas at `reached`.
fn step(
  file: String,
  text: String,
  reached: List(#(String, Int)),
  found: List(#(String, Step)),
) -> Result(Step, String) {
  use name <- result.try(name(file))
  use parts <- result.try(parts(text))
  case
    named(name, installs),
    named(name, upgrades),
    released_name(name, reached)
  {
    Ok(schema), _, _ -> creates(schema, text, reached)
    _, Ok(schema), _ -> brings_up(schema, text, reached, found)
    _, _, Ok(#(schema, last, revision)) -> moves(parts, schema, last, revision)
    _, _, _ -> beside(parts, text)
  }
}

fn brings_up(
  schema: String,
  text: String,
  reached: List(#(String, Int)),
  found: List(#(String, Step)),
) -> Result(Step, String) {
  let text = string.replace(text, "\r\n", "\n")
  let whole = text == migration(upgrade_up, upgrade_down, schema)
  case list.key_find(reached, schema), upgraded(schema, found), whole {
    Error(Nil), _, _ ->
      Error("no file before it creates Folio's tables in \"" <> schema <> "\"")
    _, True, _ ->
      Error("a file before it upgrades Folio's tables in \"" <> schema <> "\"")
    _, _, False -> Error(rewritten)
    _, _, True -> Ok(Upgrades(schema))
  }
}

const rewritten =
  "it is not the file that `folio/migration` writes. Restore it, and put changes into a release"

fn name(file: String) -> Result(String, String) {
  let digits = string.to_graphemes("0123456789")
  let stamp = string.slice(file, 0, 14) |> string.to_graphemes
  case string.drop_start(file, 14), list.length(stamp) {
    "-" <> name, 14 ->
      case
        string.ends_with(name, ".sql"),
        list.all(stamp, list.contains(digits, _))
      {
        True, True -> Ok(string.drop_end(name, 4))
        _, _ -> Error(Nil)
      }
    _, _ -> Error(Nil)
  }
  |> result.replace_error(
    "it is not a name that Cigogne reads: <14 digits>-<name>.sql",
  )
}

/// The up part's options, and the lines of the two parts.
type Parts {
  Parts(options: String, up: List(String), down: List(String))
}

/// Cut where Cigogne cuts, at the first of each guard after the one before.
fn parts(text: String) -> Result(Parts, String) {
  let cut = fn(text, guard) {
    string.split_once(text, guard)
    |> result.replace_error("it has no line `" <> guard <> "` in its place")
  }
  let lines = fn(part) { string.split(part, "\n") |> list.map(string.trim) }
  let text = string.replace(text, "\r\n", "\n")
  use #(_, rest) <- result.try(cut(text, up_guard))
  use #(up, rest) <- result.try(cut(rest, down_guard))
  use #(down, _) <- result.map(cut(rest, end_guard))
  case lines(up) {
    [options, ..up] -> Parts(options, up, lines(down))
    [] -> Parts("", [], lines(down))
  }
}

/// The schema of a file with Folio's tables, by the name that this module
/// gives it.
fn named(name: String, gives: fn(String) -> String) -> Result(String, Nil) {
  use schema <- result.try(case name {
    "folio_" <> rest -> Ok(string.drop_end(rest, 2))
    _ -> Error(Nil)
  })
  case gives(schema) == name && context_name(schema) == Ok(Nil) {
    True -> Ok(schema)
    False -> Error(Nil)
  }
}

/// The schema of a release, the revision it is at and the one it moves to. A
/// name such as `release_notes_2` is the application's own unless there is a
/// schema `notes`.
fn released_name(
  name: String,
  reached: List(#(String, Int)),
) -> Result(#(String, Int, Int), Nil) {
  list.find_map(reached, fn(schema) {
    let prefix = "release_" <> schema.0 <> "_"
    case string.starts_with(name, prefix) {
      True ->
        released(string.drop_start(name, string.length(prefix)))
        |> result.map(fn(revision) { #(schema.0, schema.1, revision) })
        |> result.replace_error(Nil)
      False -> Error(Nil)
    }
  })
}

fn creates(
  schema: String,
  text: String,
  reached: List(#(String, Int)),
) -> Result(Step, String) {
  let text = string.replace(text, "\r\n", "\n")
  let whole =
    text == migration(first_up, first_down, schema)
    || text == migration(adopt_up, adopt_down, schema)
  case list.key_find(reached, schema), whole {
    Ok(_), _ ->
      Error("a file before it creates Folio's tables in \"" <> schema <> "\"")
    _, False -> Error(rewritten)
    _, True -> Ok(Creates(schema))
  }
}

fn moves(
  file: Parts,
  schema: String,
  last: Int,
  revision: Int,
) -> Result(Step, String) {
  let number = int.to_string(revision)
  use template <- result.try(
    migration(release_up, release_down, schema)
    |> string.replace("{old}", int.to_string(revision - 1))
    |> string.replace("{new}", number)
    |> parts,
  )
  let starts = fn(part, template) {
    let template = statements(template)
    list.take(statements(part), list.length(template)) == template
  }
  use <- bool.guard(
    revision != last + 1,
    Error(
      "it moves \""
      <> schema
      <> "\" from revision "
      <> int.to_string(revision - 1)
      <> " to "
      <> number
      <> ", but the files before it leave it at "
      <> int.to_string(last),
    ),
  )
  use <- bool.guard(
    file.options != "",
    Error("a release runs in one transaction, so its up line has no option"),
  )
  use <- bool.guard(
    !starts(file.up, template.up),
    Error(
      "its up part does not start with the lines that `folio/migration` writes: the isolation level, the two limits and the rename",
    ),
  )
  use <- bool.guard(
    !starts(file.down, template.down),
    Error(
      "its down part does not turn the revision back: it does not start with the lines that `folio/migration` writes",
    ),
  )
  use <- bool.guard(
    renames(file.up) != 1 || renames(file.down) != 1,
    Error("it renames a revision more than once, up or down"),
  )
  use <- bool.guard(
    marks(file.up) != [],
    Error(
      "it both moves the revision and has the line `"
      <> beside_mark
      <> "`. Keep one",
    ),
  )
  Ok(Moves(schema, revision))
}

fn beside(file: Parts, text: String) -> Result(Step, String) {
  let line = "`" <> beside_mark <> " " <> no_reason <> "`"
  use <- bool.guard(
    renames(file.up) + renames(file.down) > 0,
    Error(
      "it renames a revision, but it is not named release_<schema>_<revision> after a file that creates Folio's tables in that schema",
    ),
  )
  let head =
    list.take_while(file.up, fn(line) {
      line == "" || string.starts_with(line, "--")
    })
  let anywhere = string.split(text, "\n") |> list.map(string.trim) |> marks
  case marks(head), anywhere {
    [], [] ->
      Error(
        "it moves no revision. Write it as a release, or add the line " <> line,
      )
    [], _ ->
      Error(
        "`"
        <> beside_mark
        <> "` counts only above the first statement of the up part",
      )
    reasons, _ ->
      case list.all(reasons, says_something) {
        True -> Ok(Beside(string.join(reasons, ", ")))
        False ->
          Error(
            "`"
            <> beside_mark
            <> "` gives no reason. Say on that line why the code that runs now may go on, or write a release",
          )
      }
  }
}

fn says_something(reason: String) -> Bool {
  reason != no_reason && has_letter(reason)
}

/// What stands behind each mark that has a line of its own.
fn marks(lines: List(String)) -> List(String) {
  list.filter_map(lines, fn(line) {
    case string.split_once(line <> " ", beside_mark <> " ") {
      Ok(#("", reason)) -> Ok(string.trim(reason))
      _ -> Error(Nil)
    }
  })
}

/// The lines that are not empty or a comment.
fn statements(part: List(String)) -> List(String) {
  list.filter(part, fn(line) { line != "" && !string.starts_with(line, "--") })
}

fn renames(part: List(String)) -> Int {
  let words =
    statements(part)
    |> string.join(" ")
    |> string.replace("\t", " ")
    |> string.replace("\"", "")
    |> string.lowercase
    |> string.split(" ")
    |> list.filter(fn(word) { word != "" })
    |> string.join(" ")
  list.length(string.split(words, "rename to folio_revision_")) - 1
}

/// A new installation and an adoption are the same step: a schema has one.
fn installs(schema: String) -> String {
  "folio_" <> schema <> "_4"
}

fn upgrades(schema: String) -> String {
  "folio_" <> schema <> "_5"
}

fn migration(up: String, down: String, schema: String) -> String {
  {
    up_guard
    <> "\n"
    <> bounds
    <> up
    <> down_guard
    <> "\n"
    <> bounds
    <> down
    <> end_guard
    <> "\n"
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

/// Every file in `priv/migrations`, hidden ones too, by name and text.
@external(erlang, "folio_migration_ffi", "read")
fn read() -> Result(List(#(String, String)), String)

@external(erlang, "folio_migration_ffi", "has_letter")
fn has_letter(text: String) -> Bool

fn written(arguments: List(String)) -> Result(String, String) {
  use #(name, text) <- result.try(file(arguments))
  write(name, text) |> result.map(string.append("Wrote ", _))
}

pub fn main() -> Nil {
  let done = case arguments() {
    ["check"] -> result.try(read(), check)
    [schema] | [schema, "adopt"] -> {
      use first <- result.try(written(arguments()))
      // Cigogne orders files by their second.
      process.sleep(1000)
      use second <- result.map(written([schema, "upgrade"]))
      first <> "\n" <> second
    }
    arguments -> written(arguments)
  }
  case done {
    Ok(said) -> io.println(said)
    Error(reason) -> fail(reason)
  }
}
