//// The text of every migration file, whole. A template is frozen once a
//// release of Folio has carried it: applications hold copies that Cigogne
//// checks by digest. When one of these tests fails, restore the template; a
//// change to Folio's tables is a new engine version with a file of its own.

import folio/migration
import gleam/int
import gleam/list
import gleam/string

const first =
  "--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
CREATE SCHEMA IF NOT EXISTS \"loans\";
CREATE TABLE \"loans\".folio_journal (
  id text COLLATE \"C\" NOT NULL, owner text NOT NULL, machine text NOT NULL,
  command text NOT NULL, moment bigint NOT NULL, result text NOT NULL,
  detail text NOT NULL, trace json NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  shard smallint NOT NULL GENERATED ALWAYS AS (
    get_byte(sha256(decode(replace(id, '\\'::text, '\\\\'::text), 'escape'::text)), 0)) STORED,
  PRIMARY KEY (shard, id));
CREATE INDEX folio_trace_age
  ON \"loans\".folio_journal (recorded_at, id) WHERE trace::text <> 'null';
CREATE TABLE \"loans\".folio_instances (
  owner text COLLATE \"C\" PRIMARY KEY, revision bigint NOT NULL,
  turn text COLLATE \"C\");
CREATE FUNCTION \"loans\".folio_recorded() RETURNS trigger LANGUAGE plpgsql AS $folio$ BEGIN
  IF NEW.turn IS NOT NULL AND NOT EXISTS (SELECT FROM \"loans\".folio_journal
    WHERE shard = get_byte(sha256(decode(replace(NEW.turn, '\\'::text, '\\\\'::text), 'escape'::text)), 0)
      AND id = NEW.turn) THEN
    RAISE EXCEPTION 'the turn has no receipt' USING ERRCODE = 'foreign_key_violation',
      CONSTRAINT = 'folio_turn_recorded', DETAIL = NEW.turn; END IF; RETURN NULL; END $folio$;
CREATE CONSTRAINT TRIGGER folio_turn_recorded AFTER INSERT OR UPDATE ON \"loans\".folio_instances
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION \"loans\".folio_recorded();
CREATE TABLE \"loans\".folio_erased (
  digest text COLLATE \"C\" PRIMARY KEY, recorded_at timestamptz NOT NULL);
CREATE TABLE \"loans\".folio_pending (
  id text COLLATE \"C\" PRIMARY KEY, due bigint NOT NULL,
  machine text COLLATE \"C\" NOT NULL, command text COLLATE \"C\" NOT NULL,
  slot text COLLATE \"C\" UNIQUE, available bigint NOT NULL DEFAULT 0,
  failures integer NOT NULL DEFAULT 0, paused boolean NOT NULL DEFAULT false,
  reason text NOT NULL DEFAULT '');
CREATE INDEX folio_ready ON \"loans\".folio_pending (due, id);
CREATE TABLE \"loans\".folio_formats (
  workflow text COLLATE \"C\" PRIMARY KEY, revision integer NOT NULL, shape text NOT NULL);
CREATE TABLE \"loans\".folio_obligations (
  id text COLLATE \"C\" PRIMARY KEY, owner text COLLATE \"C\" NOT NULL,
  asker text COLLATE \"C\", turn text COLLATE \"C\", result text, detail text,
  reply text COLLATE \"C\",
  CONSTRAINT folio_settled_whole CHECK (num_nulls(turn, result, detail) IN (0, 3)));
CREATE INDEX folio_owed ON \"loans\".folio_obligations (owner) WHERE turn IS NULL;
CREATE TABLE \"loans\".folio_deployment (
  one boolean PRIMARY KEY CHECK (one), id text NOT NULL, copy text);
CREATE VIEW \"loans\".folio_engine_4 AS SELECT 4 AS engine;
CREATE VIEW \"loans\".folio_revision_0 AS SELECT true AS released;
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
DROP VIEW \"loans\".folio_engine_4, \"loans\".folio_revision_0;
DO $folio$ BEGIN
  IF EXISTS (SELECT FROM \"loans\".folio_journal) OR EXISTS (SELECT FROM \"loans\".folio_erased)
    OR EXISTS (SELECT FROM \"loans\".folio_pending) THEN
    RAISE EXCEPTION 'the schema holds Folio receipts or pending work';
  END IF;
END $folio$;
DROP TABLE \"loans\".folio_instances, \"loans\".folio_pending, \"loans\".folio_journal, \"loans\".folio_formats,
  \"loans\".folio_erased, \"loans\".folio_obligations, \"loans\".folio_deployment;
DROP FUNCTION \"loans\".folio_recorded();
--- migration:end
"

const adoption =
  "--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
LOCK TABLE \"loans\".folio_versions IN ACCESS EXCLUSIVE MODE;
ALTER TABLE \"loans\".folio_journal
  ADD COLUMN IF NOT EXISTS recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  ADD COLUMN IF NOT EXISTS shard smallint NOT NULL GENERATED ALWAYS AS (
    get_byte(sha256(decode(replace(id, '\\'::text, '\\\\'::text), 'escape'::text)), 0)) STORED;
CREATE UNIQUE INDEX IF NOT EXISTS folio_journal_key ON \"loans\".folio_journal (shard, id);
ALTER TABLE \"loans\".folio_journal DROP CONSTRAINT folio_journal_pkey,
  ADD CONSTRAINT folio_journal_pkey PRIMARY KEY USING INDEX folio_journal_key;
CREATE INDEX IF NOT EXISTS folio_trace_age
  ON \"loans\".folio_journal (recorded_at, id) WHERE trace::text <> 'null';
ALTER TABLE \"loans\".folio_pending
  ADD COLUMN IF NOT EXISTS available bigint NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS failures integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS paused boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS reason text NOT NULL DEFAULT '';
ALTER TABLE \"loans\".folio_instances ADD COLUMN turn text COLLATE \"C\";
CREATE FUNCTION \"loans\".folio_recorded() RETURNS trigger LANGUAGE plpgsql AS $folio$ BEGIN
  IF NEW.turn IS NOT NULL AND NOT EXISTS (SELECT FROM \"loans\".folio_journal
    WHERE shard = get_byte(sha256(decode(replace(NEW.turn, '\\'::text, '\\\\'::text), 'escape'::text)), 0)
      AND id = NEW.turn) THEN
    RAISE EXCEPTION 'the turn has no receipt' USING ERRCODE = 'foreign_key_violation',
      CONSTRAINT = 'folio_turn_recorded', DETAIL = NEW.turn; END IF; RETURN NULL; END $folio$;
CREATE CONSTRAINT TRIGGER folio_turn_recorded AFTER INSERT OR UPDATE ON \"loans\".folio_instances
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION \"loans\".folio_recorded();
CREATE TABLE \"loans\".folio_erased (
  digest text COLLATE \"C\" PRIMARY KEY, recorded_at timestamptz NOT NULL);
INSERT INTO \"loans\".folio_versions (resource, shape) VALUES
  ('engine:delivery', '2'), ('engine:retention', '1'), ('engine:turn', '1')
  ON CONFLICT (resource) DO NOTHING;
CREATE TABLE \"loans\".folio_formats (
  workflow text COLLATE \"C\" PRIMARY KEY, revision integer NOT NULL, shape text NOT NULL);
INSERT INTO \"loans\".folio_formats (workflow, revision, shape)
  SELECT substr(resource, 9), 0, shape FROM \"loans\".folio_versions
  WHERE starts_with(resource, 'machine:');
CREATE TABLE IF NOT EXISTS \"loans\".folio_obligations (
  id text COLLATE \"C\" PRIMARY KEY, owner text COLLATE \"C\" NOT NULL,
  asker text COLLATE \"C\", turn text COLLATE \"C\", result text, detail text,
  reply text COLLATE \"C\",
  CONSTRAINT folio_settled_whole CHECK (num_nulls(turn, result, detail) IN (0, 3)));
CREATE INDEX IF NOT EXISTS folio_owed ON \"loans\".folio_obligations (owner) WHERE turn IS NULL;
CREATE INDEX IF NOT EXISTS folio_owing ON \"loans\".folio_journal (id) WHERE result = 'owe';
INSERT INTO \"loans\".folio_obligations (id, owner)
  SELECT id, owner FROM \"loans\".folio_journal WHERE result = 'owe'
  ON CONFLICT (id) DO NOTHING;
DROP INDEX \"loans\".folio_owing;
CREATE TABLE \"loans\".folio_deployment (
  one boolean PRIMARY KEY CHECK (one), id text NOT NULL, copy text);
CREATE VIEW \"loans\".folio_engine_4 AS SELECT 4 AS engine;
CREATE VIEW \"loans\".folio_revision_0 AS SELECT true AS released;
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
DROP VIEW \"loans\".folio_engine_4, \"loans\".folio_revision_0;
DROP TABLE \"loans\".folio_formats, \"loans\".folio_erased, \"loans\".folio_obligations, \"loans\".folio_deployment;
DROP TRIGGER folio_turn_recorded ON \"loans\".folio_instances;
DROP FUNCTION \"loans\".folio_recorded();
ALTER TABLE \"loans\".folio_instances DROP COLUMN turn;
CREATE UNIQUE INDEX IF NOT EXISTS folio_journal_key ON \"loans\".folio_journal (id);
ALTER TABLE \"loans\".folio_journal DROP COLUMN shard,
  ADD CONSTRAINT folio_journal_pkey PRIMARY KEY USING INDEX folio_journal_key;
DELETE FROM \"loans\".folio_versions WHERE resource = 'engine:turn';
--- migration:end
"

const upgrade =
  "--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW \"loans\".folio_engine_4 RENAME TO folio_engine_5;
CREATE TABLE \"loans\".folio_subscriptions (
  event text COLLATE \"C\" NOT NULL, subscriber text COLLATE \"C\" NOT NULL,
  names text[] COLLATE \"C\" NOT NULL, listener text COLLATE \"C\" NOT NULL,
  since bigint NOT NULL, ended bigint,
  PRIMARY KEY (event, subscriber));
ALTER TABLE \"loans\".folio_pending
  ADD COLUMN line text COLLATE \"C\", ADD COLUMN place integer NOT NULL DEFAULT 0,
  ADD COLUMN depth integer NOT NULL DEFAULT 0;
CREATE INDEX folio_line ON \"loans\".folio_pending (line, place) WHERE line IS NOT NULL;
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW \"loans\".folio_engine_5 RENAME TO folio_engine_4;
DO $folio$ BEGIN
  IF EXISTS (SELECT FROM \"loans\".folio_subscriptions) THEN
    RAISE EXCEPTION 'the schema holds subscriptions to its events';
  END IF;
  IF EXISTS (SELECT FROM \"loans\".folio_pending WHERE place > 0) THEN
    RAISE EXCEPTION 'the queue holds messages that keep their order';
  END IF;
END $folio$;
DROP TABLE \"loans\".folio_subscriptions;
DROP INDEX \"loans\".folio_line;
ALTER TABLE \"loans\".folio_pending DROP COLUMN line, DROP COLUMN place, DROP COLUMN depth;
--- migration:end
"

const release =
  "--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW \"loans\".folio_revision_6 RENAME TO folio_revision_7;
-- Add this release's changes below.
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW \"loans\".folio_revision_7 RENAME TO folio_revision_6;
-- Undo them below.
--- migration:end
"

const besides =
  "--- migration:up
-- folio:beside <why the code that runs now may go on beside this file>
-- If it may not, write a release instead.
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
-- Add the changes below.
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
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

pub fn upgrade_file_test() {
  let assert Ok(#("folio_loans_5", text)) = migration.file(["loans", "upgrade"])
  assert text == upgrade
}

pub fn release_file_test() {
  let assert Ok(#("release_loans_7", text)) = migration.file(["loans", "7"])
  assert text == release
}

pub fn beside_file_test() {
  let assert Ok(#("beside_loans_add_notes", text)) =
    migration.file(["loans", "beside", "add_notes"])
  assert text == besides
  list.each(["", "Notes", "add notes", "../notes", "é"], fn(name) {
    let assert Error(reason) = migration.file(["loans", "beside", name])
    assert string.contains(reason, "is not a name for a file")
  })
  let assert Error(_) = migration.file(["Loans", "beside", "notes"])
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
      let assert Error(_) = migration.file([name, "upgrade"])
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

/// `check` is a word of the command, so it writes no files for a context of
/// that name.
pub fn command_word_test() {
  list.each(
    [["check"], ["check", "1"], ["check", "adopt"], ["check", "upgrade"]],
    fn(arguments) {
      let assert Error(reason) = migration.file(arguments)
      assert string.contains(reason, "a word of this command")
    },
  )
}

// --- check -------------------------------------------------------------------

/// A file as the command writes it, `second` seconds after the others.
fn written(second: Int, arguments: List(String)) -> #(String, String) {
  let assert Ok(#(name, text)) = migration.file(arguments)
  stamped(second, name, text)
}

fn stamped(second: Int, name: String, text: String) -> #(String, String) {
  let second = string.pad_start(int.to_string(second), to: 2, with: "0")
  #("202601010000" <> second <> "-" <> name <> ".sql", text)
}

fn edited(file: #(String, String), from: String, to: String) {
  // An edit that finds nothing would leave a right file.
  let assert True = string.contains(file.1, from)
  #(file.0, string.replace(file.1, from, to))
}

/// A file of the application's own that adds a column.
fn own(second: Int, up_guard: String, above: String) -> #(String, String) {
  stamped(
    second,
    "block_members",
    up_guard
      <> "\n"
      <> above
      <> "ALTER TABLE loans.members ADD COLUMN blocked boolean NOT NULL DEFAULT false;
--- migration:down
ALTER TABLE loans.members DROP COLUMN blocked;
--- migration:end
",
  )
}

const up = "--- migration:up"

/// The files are refused for exactly one, `file`, and for this reason.
fn refused(
  files: List(#(String, String)),
  file: #(String, String),
  reason: String,
) -> Nil {
  let assert Error(problem) = migration.check(files)
  assert string.starts_with(problem, file.0 <> ": ")
  assert string.contains(problem, reason)
  assert !string.contains(problem, "\n")
}

/// Folio's tables for `loans`, and its first release.
fn base() -> List(#(String, String)) {
  [written(1, ["loans"]), written(2, ["loans", "1"])]
}

pub fn check_several_schemas_test() {
  let files = [
    written(6, ["orders", "1"]),
    own(7, up, "-- folio:beside the old code does not name the column\n"),
    written(5, ["loans", "2"]),
    written(3, ["orders", "adopt"]),
    written(4, ["orders", "upgrade"]),
    written(8, ["loans", "upgrade"]),
    ..base()
  ]
  assert migration.check(files)
    == Ok(
      "Checked 8 files in priv/migrations. Schemas: 2, releases: 3, files beside running code: 1
  loans is at revision 2
  orders is at revision 1
  20260101000007-block_members.sql goes on beside running code: the old code does not name the column",
    )
}

pub fn check_accepts_test() {
  let assert [install, release] = base()
  let accepted = fn(files) {
    let assert Ok(_) =
      migration.check([written(9, ["loans", "upgrade"]), ..files])
    Nil
  }
  // A release with changes, comments of its own and the line ends of Windows.
  let changed =
    release
    |> edited(up <> "\n", up <> "\n\n-- Members and loans.\n")
    |> edited("changes below.\n", "changes below.\nCREATE TABLE loans.a ();\n")
  accepted([install, changed])
  accepted([install, edited(changed, "\n", "\r\n")])
  // Rights on a view of Folio's move nothing.
  accepted([
    install,
    release,
    own(
      3,
      up,
      "-- folio:beside rights only
GRANT SELECT ON loans.folio_revision_1 TO app;
",
    ),
  ])
  // What cannot run in a transaction, with either spelling of the option.
  list.each([" disable_transaction", ":disable_transaction"], fn(option) {
    accepted([
      install,
      own(3, up <> option, "-- folio:beside an index changes no answer\n"),
    ])
  })
  // A reason in another script.
  accepted([install, own(3, up, "-- folio:beside 古いコードは読まない\n")])
  // A name that only looks like a release's.
  accepted([
    install,
    stamped(3, "release_notes_2", own(3, up, "-- folio:beside new table\n").1),
  ])
}

pub fn check_nothing_test() {
  let nothing = "no file that creates Folio's tables"
  let assert Error(reason) = migration.check([])
  assert string.contains(reason, nothing)
  let assert Error(reason) =
    migration.check([own(3, up, "-- folio:beside a reason\n")])
  assert string.contains(reason, nothing)
}

pub fn check_silent_file_test() {
  let file = own(3, up, "")
  refused([file, ..base()], file, "it moves no revision")
  let file = own(3, up, "-- The old code does not name the column.\n")
  refused([file, ..base()], file, "it moves no revision")
  let file = own(3, up, "-- folio:besides a reason\n")
  refused([file, ..base()], file, "it moves no revision")
}

pub fn check_untouched_beside_test() {
  let file = written(3, ["loans", "beside", "notes"])
  refused([file, ..base()], file, "gives no reason")
  // The line that the check itself proposes.
  let assert Error(problem) = migration.check([own(3, up, ""), ..base()])
  let assert Ok(#(_, line)) = string.split_once(problem, "`-- ")
  let assert Ok(#(line, _)) = string.split_once(line, "`")
  let file = own(3, up, "-- " <> line <> "\n")
  refused([file, ..base()], file, "gives no reason")
}

pub fn check_empty_reason_test() {
  list.each(["", " ", " ...", " <>", " -- 1!", " \u{2014}\u{2026}"], fn(reason) {
    let file = own(3, up, "-- folio:beside" <> reason <> "\n")
    refused([file, ..base()], file, "gives no reason")
  })
  // A second line does not make up for the untouched one.
  let file =
    written(3, ["loans", "beside", "notes"])
    |> edited("-- If it", "-- folio:beside a reason\n-- If it")
  refused([file, ..base()], file, "gives no reason")
}

pub fn check_mark_elsewhere_test() {
  let mark = "-- folio:beside a reason\n"
  let misplaced = fn(file) {
    refused([file, ..base()], file, "counts only above the first statement")
  }
  let file = own(3, up, "")
  misplaced(edited(file, "migration:down\n", "migration:down\n" <> mark))
  misplaced(#(file.0, mark <> file.1))
  misplaced(#(file.0, file.1 <> mark))
  // Inside a string, a body or a comment it is not a line of its own.
  misplaced(own(3, up, "SELECT '\n" <> mark <> "';\n"))
  misplaced(own(3, up, "/*\n" <> mark <> "*/\n"))
}

pub fn check_one_number_twice_test() {
  let file = written(3, ["loans", "1"])
  refused(
    [file, ..base()],
    #("20260101000003-release_loans_1.sql", ""),
    "from revision 0 to 1, but the files before it leave it at 1",
  )
}

pub fn check_gap_test() {
  let file = written(3, ["loans", "3"])
  refused(
    [file, ..base()],
    file,
    "from revision 2 to 3, but the files before it leave it at 1",
  )
  // The numbers of one schema do not count for another.
  let file = written(5, ["orders", "2"])
  refused(
    [written(4, ["orders"]), file, ..base()],
    file,
    "\"orders\" from revision 1 to 2, but the files before it leave it at 0",
  )
}

pub fn check_order_test() {
  // Two branches: the second release has the older stamp.
  let assert Error(problems) =
    migration.check([
      written(1, ["loans"]),
      written(3, ["loans", "1"]),
      written(2, ["loans", "2"]),
    ])
  assert string.contains(problems, "from revision 1 to 2, but")
}

pub fn check_edited_up_test() {
  let install = written(1, ["loans"])
  let file = written(2, ["loans", "1"])
  let starts = "its up part does not start with the lines"
  let wrong = fn(from, to) {
    let assert Ok(#(above, below)) =
      string.split_once(file.1, "--- migration:down")
    let above = edited(#(file.0, above), from, to)
    let file = #(file.0, above.1 <> "--- migration:down" <> below)
    refused([install, file], file, starts)
  }
  wrong("ALTER VIEW", "-- ALTER VIEW")
  wrong("ALTER VIEW", "/*\nALTER VIEW")
  wrong("SET LOCAL lock_timeout = '2s';\n", "")
  wrong("SET LOCAL idle_in_transaction_session_timeout = '4s';\n", "")
  wrong("'4s'", "'60s'")
  wrong("SET TRANSACTION", "CREATE TABLE loans.a ();\nSET TRANSACTION")
  wrong("ALTER VIEW", "CREATE TABLE loans.a ();\nALTER VIEW")
  wrong("TO folio_revision_1", "TO folio_revision_2")
  wrong("\"loans\"", "\"orders\"")
}

pub fn check_edited_down_test() {
  let install = written(1, ["loans"])
  let file = written(2, ["loans", "1"])
  let back = "its down part does not turn the revision back"
  let wrong = fn(from, to) {
    let assert Ok(#(above, below)) =
      string.split_once(file.1, "--- migration:down")
    let below = edited(#(file.0, below), from, to)
    let file = #(file.0, above <> "--- migration:down" <> below.1)
    refused([install, file], file, back)
  }
  wrong("ALTER VIEW", "-- ALTER VIEW")
  wrong("ALTER VIEW \"loans\".folio_revision_1 RENAME TO folio_revision_0;", "")
  wrong("SET LOCAL statement_timeout = '4s';\n", "")
  wrong("SET LOCAL idle_in_transaction_session_timeout = '4s';\n", "")
  wrong("SET LOCAL", "DROP TABLE loans.a;\nSET LOCAL")
}

pub fn check_moves_again_test() {
  let install = written(1, ["loans"])
  let file = written(2, ["loans", "1"])
  let again =
    "ALTER VIEW loans.folio_revision_1\n  rename  to folio_revision_2;\n"
  let twice = "it renames a revision more than once"
  let up = edited(file, "changes below.\n", "changes below.\n" <> again)
  refused([install, up], up, twice)
  let down = edited(file, "Undo them below.\n", "Undo them below.\n" <> again)
  refused([install, down], down, twice)
}

pub fn check_no_transaction_test() {
  let install = written(1, ["loans"])
  let file =
    written(2, ["loans", "1"]) |> edited(up, up <> " disable_transaction")
  refused([install, file], file, "one transaction")
}

/// A release that also says that nothing moves.
pub fn check_both_test() {
  let install = written(1, ["loans"])
  let file =
    written(2, ["loans", "1"])
    |> edited(up <> "\n", up <> "\n-- folio:beside nothing changes\n")
  refused([install, file], file, "both")
}

pub fn check_hidden_release_test() {
  let unnamed = "it renames a revision, but it is not named"
  let release = written(3, ["loans", "2"]).1
  let file = stamped(3, "block_members", release)
  refused([file, ..base()], file, unnamed)
  // A reason does not cover a rename.
  let file =
    own(
      3,
      up,
      "-- folio:beside nothing changes
ALTER VIEW \"loans\".folio_revision_1 RENAME TO \"folio_revision_2\";
",
    )
  refused([file, ..base()], file, unnamed)
  // Folio's tables come first, and `loans` has them only in `base`.
  let file = written(3, ["orders", "1"])
  refused([file, ..base()], file, unnamed)
}

pub fn check_first_file_test() {
  let file =
    written(1, ["loans"])
    |> edited("--- migration:end", "DROP SCHEMA loans;\n--- migration:end")
  let assert Error(problems) = migration.check([file])
  assert string.contains(problems, "is not the file that")
  let file = written(3, ["loans", "adopt"])
  refused([file, ..base()], file, "a file before it creates")
}

pub fn check_upgrade_test() {
  let file = written(3, ["loans", "upgrade"])
  // Without it no release of this version starts.
  let assert Error(problem) = migration.check(base())
  assert string.contains(problem, "folio/migration -- loans upgrade")
  let wrong = edited(file, "since bigint NOT NULL", "since bigint")
  refused([wrong, ..base()], wrong, "is not the file that")
  let early = written(0, ["loans", "upgrade"])
  refused([early, ..base()], early, "no file before it creates")
  let again = written(4, ["loans", "upgrade"])
  refused([file, again, ..base()], again, "a file before it upgrades")
}

/// Only what Cigogne reads.
pub fn check_other_files_test() {
  let text = own(3, up, "-- folio:beside a reason\n").1
  list.each(
    [
      "README.md", "V3__block_members.sql", "003_block_members.up.sql",
      "2026010100000-short.sql", "20260101000003_block_members.sql",
      "20260101000003-block_members.sql.bak",
    ],
    fn(name) {
      let file = #(name, text)
      refused([file, ..base()], file, "is not a name that Cigogne reads")
    },
  )
  list.each(["up", "down", "end"], fn(guard) {
    let file =
      own(3, up, "-- folio:beside a reason\n")
      |> edited("--- migration:" <> guard, "-- " <> guard)
    refused([file, ..base()], file, "has no line `--- migration:" <> guard)
  })
}

/// Every wrong file is named, in the order in which they run.
pub fn check_all_problems_test() {
  let assert Error(problems) =
    migration.check([
      own(9, up, ""),
      written(3, ["loans", "beside", "notes"]),
      ..base()
    ])
  let assert [first, second] = string.split(problems, "\n")
  assert string.starts_with(first, "20260101000003-beside_loans_notes.sql: ")
  assert string.starts_with(second, "20260101000009-block_members.sql: ")
}
