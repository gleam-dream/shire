//// The Postgres backend: every promise of the port (`shire/backend`) on
//// PostgreSQL, through `pog`.
////
//// ## Where things live
////
//// A schema holds one or more state machines; the usual choice is one schema
//// per bounded context, all its state machines in it. Each state machine may
//// have a database and a pool of its own: a `Store` says which schema,
//// through which pool. Everything the library keeps for a state machine
//// lives in its store's schema, in tables named `shire_*`, every row of
//// them but the version's under the state machine's name, first in each
//// key and index; every statement names the state machine, so state
//// machines that share a schema are as apart as in two:
////
//// | Table              | Holds                                                                  |
//// | ------------------ | ---------------------------------------------------------------------- |
//// | `shire_version`    | the version the schema's tables are installed at                       |
//// | `shire_partitions` | one row per partition: its lock, and how many lines and turns it wrote |
//// | `shire_records`    | each turn's id recorded: its command, outcome and time                 |
//// | `shire_outbox`     | each line a turn wrote, numbered per partition                         |
//// | `shire_timers`     | one row per (partition, signal), with its generation                   |
//// | `shire_places`     | its place in each partition it reads                                   |
//// | `shire_calls`      | each outside call it made with no result stored: begun, claimed        |
//// | `shire_owed`       | each answer it owes: to whom, and since when                           |
//// | `shire_marks`      | how far this state machine has walked each source's lines              |
//// | `shire_edges`      | where each of its edges from now starts                                |
//// | `shire_tracks`     | what is recorded of the tries of this state machine's work             |
//// | `shire_documents`  | the states a `storage.document` keeps                                  |
////
//// A reader's place in a source partition, its scan marks, and the tracks
//// of its work, live in the READER's schema: the delivery's turn commits
//// in the reader's database, and moves the reader's place in that same
//// commit. A source's lines are read
//// from the source's `shire_outbox` through the SOURCE's own store,
//// whether source and reader share a schema or not. So every statement on
//// a state machine's rows runs through that state machine's own pool, and
//// the role of a schema's state machines needs exactly these grants on
//// that schema, and none at all on another schema, whether its state
//// machines read others or not:
////
//// - `USAGE` on the schema, and on its `shire_track_order` and
////   `shire_owed_order` sequences;
//// - `SELECT` on `shire_version`;
//// - `SELECT` and `INSERT` on `shire_records` and `shire_outbox`, which
////   are written once and never changed, and `UPDATE` of the `answer`
////   column of `shire_records` only: a record owed its answer is answered
////   by the turn that settles it;
//// - `SELECT`, `INSERT` and `UPDATE` on `shire_partitions`,
////   `shire_timers`, `shire_places`, `shire_calls`, `shire_marks` and
////   `shire_tracks`, and on `shire_documents` when the state machine keeps
////   its states with `storage.document`;
//// - `SELECT`, `INSERT` and `DELETE` on `shire_owed`, whose rows are
////   written once and deleted when settled;
//// - `DELETE` on `shire_calls` and `shire_tracks`;
//// - `SELECT` and `INSERT` on `shire_edges`.
////
//// Rows only open work needs are deleted when the work closes, in the
//// commit that closes it: an answer owed once settled, a call's row once
//// its result is stored or a person passed it over, and the open track of
//// work tried again once it passes. Nothing else is ever deleted. The
//// process that runs a reader holds the source's store too, with the
//// source's own role.
////
//// `system.watch` counts each table's rows of a state machine exactly up
//// to 1,000; past that it gives an estimate from the statistics: the
//// table's live rows by the statistics collector, times the state
//// machine's share of the table in the last `ANALYZE` (the whole table
//// before the first). It never scans a table.
////
//// ## A turn
////
//// One transaction on the state machine's pool. Its first statement reads
//// the tables' version (`known`), takes the partition's row lock, with
//// `lock_timeout` set inside that same statement, and reads how many lines
//// the partition wrote: tables at another version refuse the turn
//// (`Unanswered`), a lock not taken in time is `LockNotTaken`, and nothing
//// was written. Then the
//// turn's work runs; then the record, the lines (numbered after the
//// partition's last) and the timer changes are written, and the
//// transaction commits. Any statement error before the commit rolls the
//// whole turn back. A commit sent whose reply never came is
//// `OutcomeUnknown`.
////
//// The lock budget must stay below the pool's own checkout limit (5
//// seconds with pgo 0.20), which also bounds a turn that runs too long:
//// the pool takes the connection back and the turn writes nothing, unless
//// the commit itself was in flight, which is unknown.
////
//// Do not set `transaction_timeout` or `idle_in_transaction_session_timeout`
//// on these connections: pgo 0.20 keeps a connection the server closed
//// among its pool's connections, and every statement on it fails (see the
//// tests). Every operation, a turn or a read, gets its connection one way
//// (`connected`): one whose connection turns out closed before anything of
//// it reached the database is tried again on another checkout.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import pog
import shire
import shire/backend.{
  type Backend, type Candidate, type Claim, type Ending, type Entry,
  type Failure, type Line, type Mark, type Reading, type Record, type Session,
  type Stored, type Timer, type TimerChange, type TurnFailure, type Walked,
  Backend, Candidate, Commit, Installed, LockNotTaken, Mark, NotInstalled,
  OutcomeUnknown, Rollback, Seen, Session, StoreDown, Stored, Timer, TurnCrashed,
  Unanswered, Walked,
}
import shire/contract.{type Id, type Name, type Partition}
import shire/storage.{LoadFailed, SaveFailed}
import shire/work.{
  type Chain, type LineId, type Root, type Track, type Why, type Work, Chain,
  Deliver, Fire, LineId, Root, TimerId, Track,
}

// The clock.

/// The system's wall clock: the one clock for a Postgres backend in
/// production. Tests give the backend a manual clock instead.
pub fn wall_clock() -> Timestamp {
  timestamp.system_time()
}

// Schemas.

/// The name of a schema of one or more state machines, checked to be a plain
/// lowercase SQL identifier, and always quoted where it is written into SQL.
pub opaque type Schema {
  Schema(name: String)
}

/// Why a text is not a schema name.
pub type SchemaError {
  /// A schema name is 1 to 63 characters of `a`-`z`, `0`-`9` and `_`,
  /// starting with a letter or `_`, and not starting with `pg_`.
  NotAnIdentifier(given: String)
}

/// A schema name, if `name` is one.
pub fn schema(name: String) -> Result(Schema, SchemaError) {
  let codes =
    string.to_utf_codepoints(name) |> list.map(string.utf_codepoint_to_int)
  let first_ok = case codes {
    [first, ..] -> is_lower(first) || first == 95
    [] -> False
  }
  let rest_ok =
    list.all(codes, fn(code) { is_lower(code) || is_digit(code) || code == 95 })
  case
    first_ok
    && rest_ok
    && string.length(name) <= 63
    && !string.starts_with(name, "pg_")
  {
    True -> Ok(Schema(name))
    False -> Error(NotAnIdentifier(name))
  }
}

fn is_lower(code: Int) -> Bool {
  code >= 97 && code <= 122
}

fn is_digit(code: Int) -> Bool {
  code >= 48 && code <= 57
}

/// The text of a schema name.
pub fn schema_name(schema: Schema) -> String {
  schema.name
}

/// A table of the library's in a schema, quoted.
fn table(schema: Schema, name: String) -> String {
  "\"" <> schema.name <> "\"." <> name
}

// Stores.

/// Which schema holds one state machine's rows, and how this backend reaches
/// them.
pub opaque type Store {
  Store(
    state_machine: Name,
    connection: pog.Connection,
    schema: Schema,
    lock_budget: Int,
    /// The version of the tables it expects.
    knows: Int,
  )
}

/// The store of a state machine: its turns, its timers, its reading of others
/// and what others read of it, all in `schema`, through `connection`. Other
/// stores may name the same schema. The partition lock is waited for at
/// most 1 second (see `lock_budget`).
pub fn store(
  state_machine state_machine: Name,
  connection connection: pog.Connection,
  schema schema: Schema,
) -> Store {
  Store(
    state_machine:,
    connection:,
    schema:,
    lock_budget: 1000,
    knows: current(),
  )
}

/// Why a lock budget was not taken.
pub type BudgetError {
  /// A budget is from 1 millisecond to 4 seconds: below the pool's own
  /// checkout limit, so a lock not taken is certain, never a timeout.
  BudgetOutOfRange(given: Duration)
}

/// How long a turn waits for its partition's lock before it answers
/// `Busy`.
pub fn lock_budget(
  store: Store,
  budget: Duration,
) -> Result(Store, BudgetError) {
  let #(seconds, nanoseconds) = duration.to_seconds_and_nanoseconds(budget)
  let milliseconds = seconds * 1000 + nanoseconds / 1_000_000
  case milliseconds >= 1 && milliseconds <= 4000 {
    True -> Ok(Store(..store, lock_budget: milliseconds))
    False -> Error(BudgetOutOfRange(budget))
  }
}

// The backend.

/// Why a backend was not made.
pub type BackendError {
  /// More than one store was given for this state machine.
  StoreGivenTwice(state_machine: Name)
}

/// A Postgres backend over `stores`, one per state machine it runs or reads, on
/// `clock` (`wall_clock` in production).
pub fn backend(
  stores stores: List(Store),
  clock clock: fn() -> Timestamp,
) -> Result(Backend, BackendError) {
  use stores <- result.map(
    list.try_fold(stores, dict.new(), fn(found, store) {
      case dict.has_key(found, store.state_machine) {
        True -> Error(StoreGivenTwice(store.state_machine))
        False -> Ok(dict.insert(found, store.state_machine, store))
      }
    }),
  )
  Backend(
    native: to_dynamic(PostgresBackend(stores)),
    kind:,
    now: clock,
    document:,
    installation: fn(state_machine) {
      use <- guarded
      use store <- result.try(running(stores, state_machine))
      installation(store)
    },
    turn: fn(state_machine, partition, entry, work) {
      use store <- result.try(
        running(stores, state_machine)
        |> result.map_error(fn(failure) { Unanswered(failure.reason) }),
      )
      turn(store, partition, entry, work)
    },
    query: fn(state_machine, partition, read) {
      use <- guarded
      use store <- result.try(running(stores, state_machine))
      query(store, partition, read)
    },
    recorded: fn(state_machine, partition, id) {
      use <- guarded
      use store <- result.try(running(stores, state_machine))
      recorded_query(store, partition, id)
      |> execute(store)
      |> recorded
    },
    survey: fn(reader, sources, at_most, claim) {
      use <- guarded
      use store <- result.try(running(stores, reader))
      survey(store, sources, at_most, claim)
    },
    walk: fn(source, readings, limit) {
      use <- guarded
      use store <- result.try(running(stores, source))
      walk(store, readings, limit)
    },
    frontier: fn(source) {
      use <- guarded
      use store <- result.try(running(stores, source))
      frontier(store)
    },
    starts: fn(reader, edges) {
      use <- guarded
      use store <- result.try(running(stores, reader))
      starts(store, edges)
    },
    note: fn(reader, walked, claim) {
      use <- guarded
      use store <- result.try(running(stores, reader))
      note(store, walked, claim)
    },
    heads: fn(source, places) {
      use <- guarded
      use store <- result.try(running(stores, source))
      heads(store, places)
    },
    claim: fn(reader, works, claim) {
      use <- guarded
      use store <- result.try(running(stores, reader))
      claim_work(store, works, claim)
    },
    advance: fn(reader, line) {
      use <- guarded
      use store <- result.try(running(stores, reader))
      advance(store, line)
    },
    offered: fn(reader, line, at) {
      use <- guarded
      use store <- result.try(running(stores, reader))
      offered(store, line, at)
    },
    begin_call: fn(reader, line, claim) {
      use <- guarded
      use store <- result.try(running(stores, reader))
      begin_call(store, line, claim)
    },
    release: fn(reader, holder) {
      use <- guarded
      use store <- result.try(running(stores, reader))
      release(store, holder)
    },
    places: fn(reader, source) {
      use <- guarded
      use store <- result.try(running(stores, reader))
      places(store, source)
    },
    line: fn(id) {
      use <- guarded
      use store <- result.try(running(stores, id.of))
      line(store, id)
    },
    next_wake: fn(state_machines, claim) {
      use <- guarded
      use stores <- result.try(list.try_map(state_machines, running(stores, _)))
      next_wake(stores, claim)
    },
    watched: fn(reader) {
      use <- guarded
      use store <- result.try(running(stores, reader))
      watched(store)
    },
    first_after: fn(source, marks) {
      use <- guarded
      use store <- result.try(running(stores, source))
      first_after(store, marks)
    },
    track: fn(work) {
      use <- guarded
      use store <- result.try(running(stores, owner(work)))
      track(store, work)
    },
    keep_track: fn(work, track) {
      use <- guarded
      use store <- result.try(running(stores, owner(work)))
      keep_track(store, work, track)
    },
    unpark: fn(work, track) {
      use <- guarded
      use store <- result.try(running(stores, owner(work)))
      unpark(store, work, track)
    },
    pass_over: fn(work, track, owed) {
      use <- guarded
      use store <- result.try(running(stores, owner(work)))
      pass_over(store, work, track, owed)
    },
    set_aside: fn() {
      use <- guarded
      set_aside(stores)
    },
    unread: fn(source, readers) {
      use <- guarded
      use store <- result.try(running(stores, source))
      unread(store, readers)
    },
    contents: fn(state_machine, partition) {
      use <- guarded
      use store <- result.try(running(stores, state_machine))
      contents(store, partition)
    },
    owed: fn(state_machine) {
      use <- guarded
      use store <- result.try(running(stores, state_machine))
      owed_query(store, None)
      |> execute(store)
      |> result.map(fn(returned) { returned.rows })
      |> result.map_error(query_failed)
    },
  )
}

/// An operation outside a turn, whose crash (a value the driver could not
/// decode, a connection that went away under it) is a store that did not
/// answer: nothing of it was written, or it wrote one statement that
/// committed on its own.
fn guarded(operation: fn() -> Result(a, Failure)) -> Result(a, Failure) {
  case rescue(operation) {
    Ok(done) -> done
    Error(reason) -> Error(StoreDown(reason))
  }
}

/// The store of a state machine.
fn running(
  stores: Dict(Name, Store),
  state_machine: Name,
) -> Result(Store, Failure) {
  dict.get(stores, state_machine)
  |> result.replace_error(StoreDown(
    "the backend has no store for the state machine "
    <> contract.name_text(state_machine),
  ))
}

/// The state machine whose schema keeps a piece of work's place, timer and
/// track: the reader's (of a call, the caller's), the timer's.
fn owner(work: Work) -> Name {
  case work {
    Deliver(reader, _) -> reader
    work.Call(call) -> call.of
    Fire(timer) -> timer.of
  }
}

/// The handle a Postgres backend gives as its own.
type PostgresBackend {
  PostgresBackend(stores: Dict(Name, Store))
}

/// The handle a Postgres backend gives a turn (`writable`, on the turn's
/// own connection) or a query (on the pool).
type PostgresTurn {
  PostgresTurn(
    connection: pog.Connection,
    schema: Schema,
    state_machine: Name,
    partition: Partition,
    writable: Bool,
  )
}

// Installing.

/// One version of a schema's tables, to apply in order with an
/// application's own migration tool, each in one transaction: `sql` is
/// one or more statements separated by `;` and line breaks, for the
/// schema given to `migrations`, and ends by recording `version`. The
/// first creates the tables; each after it is a step that upgrades the
/// tables of the version before it in place, keeping what they hold, and
/// refuses tables at any other version.
pub type Migration {
  Migration(version: Int, name: String, sql: String)
}

/// The versions of the library's tables in `schema`, oldest first, once
/// for every state machine the schema holds. The schema itself must exist.
/// A version once published never changes, so a migration tool that
/// applied some of them applies the rest. Applying the first twice is
/// refused by the database (its tables exist already) and changes
/// nothing.
pub fn migrations(schema: Schema) -> List(Migration) {
  [
    Migration(
      version: first_version,
      name: "shire tables",
      sql: statements(created(schema)),
    ),
    ..list.index_map(upgrades(schema), fn(upgrade, index) {
      let #(name, upgrading) = upgrade
      step(schema, from: first_version + index, name:, statements: upgrading)
    })
  ]
}

/// The first version a deployed store can hold. There is no step from an
/// earlier one.
const first_version = 13

/// The version of the tables this module reads and writes: the last of
/// `migrations`.
fn current() -> Int {
  first_version + list.length(upgrades(Schema("shire")))
}

/// Each step from a version to the next, oldest first, as its name and its
/// statements: the first upgrades the tables of `first_version`. A store
/// holds work that must survive every later release, so a change of the
/// tables is a new step appended here, never an edit of `created` or of
/// a step published; `test/postgres/versions/` records every published
/// version, and a test fails when one differs from its record. No
/// statement holds a `;` followed by a line break.
fn upgrades(_schema: Schema) -> List(#(String, List(String))) {
  []
}

/// Internal: the step that upgrades the tables of `schema` from version
/// `from` to the next with `statements`, in one transaction: it takes the
/// schema's install lock and the lock of its version (see `known`),
/// refuses tables at any other version, applies the statements, and
/// records the next version.
@internal
pub fn step(
  schema: Schema,
  from from: Int,
  name name: String,
  statements upgrading: List(String),
) -> Migration {
  let version = table(schema, "shire_version")
  let guard =
    "DO $$ BEGIN IF (SELECT version FROM "
    <> version
    <> ") IS DISTINCT FROM "
    <> int.to_string(from)
    <> " THEN RAISE EXCEPTION 'shire: this step upgrades tables at version "
    <> int.to_string(from)
    <> ", and they are at %', (SELECT version FROM "
    <> version
    <> "); END IF; END $$"
  Migration(
    version: from + 1,
    name:,
    sql: statements(
      list.flatten([
        [
          install_lock(schema),
          // Every write reads the version first, and keeps its lock until
          // its transaction ends (`known`): the step waits for the writes
          // in flight, and the writes after it wait for its commit, and
          // then read the version it recorded.
          "LOCK TABLE " <> version <> " IN ACCESS EXCLUSIVE MODE",
          guard,
        ],
        upgrading,
        ["UPDATE " <> version <> " SET version = " <> int.to_string(from + 1)],
      ]),
    ),
  )
}

/// Statements as one text: each ends with `;` and a line break.
fn statements(statements: List(String)) -> String {
  string.join(statements, ";\n") <> ";\n"
}

/// The statement that takes the lock of installing the tables of
/// `schema`, until its transaction ends.
fn install_lock(schema: Schema) -> String {
  "SELECT 1 FROM (SELECT pg_advisory_xact_lock(hashtext('shire install "
  <> schema.name
  <> "'))) AS locked"
}

/// The statements that create the tables at `first_version`. The version
/// is recorded last, so tables created in part have none.
fn created(schema: Schema) -> List(String) {
  let t = table(schema, _)
  [
    "CREATE TABLE " <> t("shire_partitions") <> " (
  state_machine text NOT NULL,
  partition text NOT NULL,
  written bigint NOT NULL,
  turns bigint NOT NULL DEFAULT 0,
  PRIMARY KEY (state_machine, partition)
)",
    "CREATE TABLE " <> t("shire_records") <> " (
  state_machine text NOT NULL,
  partition text NOT NULL,
  id text NOT NULL,
  command text,
  answer text,
  refusal text,
  origin text,
  root text,
  depth integer,
  at timestamptz NOT NULL,
  CHECK (answer IS NULL OR refusal IS NULL),
  CHECK (command IS NOT NULL OR (answer IS NULL AND refusal IS NULL
    AND origin IS NULL)),
  CHECK ((origin IS NULL) <> (root IS NULL)),
  CHECK ((root IS NULL) = (depth IS NULL)),
  PRIMARY KEY (state_machine, partition, id)
)",
    "CREATE TABLE " <> t("shire_outbox") <> " (
  state_machine text NOT NULL,
  partition text NOT NULL,
  seq bigint NOT NULL,
  cause text NOT NULL,
  kind text NOT NULL CHECK (kind IN ('fact', 'tell', 'ask', 'answer', 'call')),
  addressee text,
  name text,
  topic text,
  to_partition text,
  ask_seq bigint,
  outside text,
  reply text CHECK (reply IN ('answered', 'refused', 'passed-over')),
  body text NOT NULL,
  root text NOT NULL,
  depth integer NOT NULL,
  tx bigint NOT NULL DEFAULT (pg_current_xact_id()::text::bigint),
  at timestamptz NOT NULL,
  PRIMARY KEY (state_machine, partition, seq)
)",
    "CREATE INDEX shire_outbox_commits ON "
      <> t("shire_outbox")
      <> " (state_machine, tx, partition, seq)",
    "CREATE TABLE " <> t("shire_timers") <> " (
  state_machine text NOT NULL,
  partition text NOT NULL,
  signal text NOT NULL,
  due timestamptz NOT NULL,
  generation bigint NOT NULL,
  status text NOT NULL CHECK (status IN ('armed', 'disarmed', 'fired')),
  root text NOT NULL,
  depth integer NOT NULL,
  " <> schedule_columns(work_states) <> ",
  PRIMARY KEY (state_machine, partition, signal)
)",
    "CREATE INDEX shire_timers_armed ON "
      <> t("shire_timers")
      <> " (state_machine, due) WHERE status = 'armed' AND schedule <> 'parked'",
    "CREATE INDEX shire_timers_ends ON "
      <> t("shire_timers")
      <> " (state_machine, ends) WHERE ends IS NOT NULL",
    "CREATE INDEX shire_timers_parked ON "
      <> t("shire_timers")
      <> " (state_machine, partition) WHERE schedule = 'parked'",
    "CREATE TABLE " <> t("shire_places") <> " (
  state_machine text NOT NULL,
  source text NOT NULL,
  partition text NOT NULL,
  next bigint NOT NULL,
  upto bigint NOT NULL,
  since timestamptz NOT NULL,
  head bigint,
  " <> schedule_columns(work_states) <> ",
  PRIMARY KEY (state_machine, source, partition)
)",
    "CREATE INDEX shire_places_behind ON "
      <> t("shire_places")
      <> " (state_machine, source, since, partition)
  WHERE next <= upto AND schedule <> 'parked'",
    "CREATE INDEX shire_places_ends ON "
      <> t("shire_places")
      <> " (state_machine, ends) WHERE ends IS NOT NULL",
    "CREATE INDEX shire_places_parked ON "
      <> t("shire_places")
      <> " (state_machine, source) WHERE schedule = 'parked'",
    "CREATE TABLE " <> t("shire_marks") <> " (
  state_machine text NOT NULL,
  source text NOT NULL,
  tx bigint NOT NULL,
  partition text NOT NULL,
  seq bigint NOT NULL,
  PRIMARY KEY (state_machine, source)
)",
    "CREATE TABLE " <> t("shire_edges") <> " (
  state_machine text NOT NULL,
  source text NOT NULL,
  kind text NOT NULL,
  tx bigint NOT NULL,
  partition text NOT NULL,
  seq bigint NOT NULL,
  PRIMARY KEY (state_machine, source, kind)
)",
    // One order for the tracks of every state machine of the schema.
    "CREATE SEQUENCE " <> t("shire_track_order"),
    "CREATE TABLE " <> t("shire_tracks") <> " (
  state_machine text NOT NULL,
  work text NOT NULL,
  tries integer NOT NULL,
  counted integer NOT NULL,
  retry_at timestamptz,
  last text,
  status text NOT NULL CHECK (status IN ('open', 'parked', 'skipped')),
  detail text NOT NULL,
  recorded_at timestamptz NOT NULL,
  recorded bigint NOT NULL,
  PRIMARY KEY (state_machine, work)
)",
    "CREATE INDEX shire_tracks_set_aside ON "
      <> t("shire_tracks")
      <> " (state_machine, recorded_at, recorded) WHERE status <> 'open'",
    "CREATE TABLE " <> t("shire_documents") <> " (
  state_machine text NOT NULL,
  partition text NOT NULL,
  body text NOT NULL,
  PRIMARY KEY (state_machine, partition)
)",
    "CREATE TABLE " <> t("shire_calls") <> " (
  state_machine text NOT NULL,
  partition text NOT NULL,
  seq bigint NOT NULL,
  at timestamptz NOT NULL,
  " <> schedule_columns(work_states) <> ",
  begun timestamptz,
  PRIMARY KEY (state_machine, partition, seq)
)",
    "CREATE INDEX shire_calls_pending ON "
      <> t("shire_calls")
      <> " (state_machine, at, partition, seq)",
    "CREATE INDEX shire_calls_ends ON "
      <> t("shire_calls")
      <> " (state_machine, ends) WHERE ends IS NOT NULL",
    "CREATE INDEX shire_calls_begun ON "
      <> t("shire_calls")
      <> " (state_machine, begun) WHERE begun IS NOT NULL",
    "CREATE INDEX shire_calls_parked ON "
      <> t("shire_calls")
      <> " (state_machine, partition) WHERE schedule = 'parked'",
    // An answer owed, until the turn that settles it deletes it: to the
    // direct caller of the record `id`, or to the ask `asked` (its line
    // and chain, as one text); `n` orders them as owed, one order for the
    // schema.
    "CREATE SEQUENCE " <> t("shire_owed_order"),
    "CREATE TABLE " <> t("shire_owed") <> " (
  state_machine text NOT NULL,
  partition text NOT NULL,
  id text NOT NULL,
  n bigint NOT NULL,
  command text NOT NULL,
  asked text,
  since timestamptz NOT NULL,
  PRIMARY KEY (state_machine, partition, id)
)",
    "CREATE INDEX shire_owed_in_order ON "
      <> t("shire_owed")
      <> " (state_machine, partition, n)",
    "CREATE TABLE " <> t("shire_version") <> " (
  one boolean PRIMARY KEY DEFAULT true CHECK (one),
  version integer NOT NULL
)",
    "INSERT INTO "
      <> t("shire_version")
      <> " (version) VALUES ("
      <> int.to_string(first_version)
      <> ")",
  ]
}

/// Why `install` installed nothing more.
pub type InstallError {
  /// The tables are at a version newer than this module knows: a release
  /// older than the one that upgraded them never writes into them.
  NewerThanKnown(found: Int, known: Int)
  /// The tables are at a version older than the first a deployed store can
  /// hold (`oldest`), from which no step upgrades them.
  OlderThanKnown(found: Int, oldest: Int)
  /// The schema holds tables, indexes or sequences of the library (`found`)
  /// and no version recorded: an install applied in part, or something
  /// removed by hand. A person decides what they hold.
  HalfInstalled(found: List(String))
  /// The database refused or did not answer; nothing more was installed.
  InstallFailed(reason: String)
}

/// Install the library's tables in `schema`, creating the schema if it is
/// missing, or upgrade them to the version this module reads and writes,
/// as a deploy step runs before the copies of a new release start: an
/// application with a migration tool applies `migrations` instead. Each
/// version above the one installed is applied in a transaction of its
/// own, with the record of its version, under a lock of the schema: any
/// number of copies may install at once, each version is applied once,
/// and one that fails or is cut off leaves the tables at the version
/// before it. Installing again changes nothing. The role needs to create
/// the schema, or own it, and to own its tables.
pub fn install(
  connection: pog.Connection,
  schema: Schema,
) -> Result(Nil, InstallError) {
  install_from(connection, schema, migrations(schema))
}

/// Internal: `install`, of the versions `versions` instead of
/// `migrations(schema)`.
@internal
pub fn install_from(
  connection: pog.Connection,
  schema: Schema,
  versions: List(Migration),
) -> Result(Nil, InstallError) {
  use applied <- result.try(install_next(connection, schema, versions))
  case applied {
    True -> install_from(connection, schema, versions)
    False -> Ok(Nil)
  }
}

/// What a schema holds of the library's tables.
type Found {
  /// Nothing of them.
  Absent
  /// The tables, at a version.
  At(version: Int)
  /// Some of them, and no version.
  Partly(found: List(String))
}

/// Apply the version after the one installed, if there is one, in one
/// transaction under the schema's install lock; whether one was applied.
fn install_next(
  connection: pog.Connection,
  schema: Schema,
  versions: List(Migration),
) -> Result(Bool, InstallError) {
  let installed =
    pog.transaction(connection, fn(conn) {
      let exec = fn(sql) {
        pog.query(sql)
        |> pog.execute(conn)
        |> result.map_error(fn(error) { InstallFailed(describe(error)) })
      }
      use _ <- result.try(exec(install_lock(schema)))
      use _ <- result.try(exec(
        "CREATE SCHEMA IF NOT EXISTS \"" <> schema.name <> "\"",
      ))
      use found <- result.try(holding(conn, schema))
      use next <- result.try(next(found, versions))
      case next {
        None -> Ok(False)
        Some(version) -> {
          use _ <- result.try(
            string.split(version.sql, ";\n")
            |> list.filter(fn(statement) { string.trim(statement) != "" })
            |> list.try_each(exec),
          )
          use recorded <- result.try(holding(conn, schema))
          case recorded == At(version.version) {
            True -> Ok(True)
            False ->
              Error(InstallFailed(
                "version "
                <> int.to_string(version.version)
                <> " did not record itself",
              ))
          }
        }
      }
    })
  case installed {
    Ok(applied) -> Ok(applied)
    Error(pog.TransactionRolledBack(error)) -> Error(error)
    Error(pog.TransactionQueryError(error)) ->
      Error(InstallFailed(describe(error)))
  }
}

/// The version to apply after what is `found`, if any is left.
fn next(
  found: Found,
  versions: List(Migration),
) -> Result(Option(Migration), InstallError) {
  let oldest = list.first(versions) |> result.map(fn(first) { first.version })
  let known = list.last(versions) |> result.map(fn(last) { last.version })
  case found, oldest, known {
    _, Error(Nil), _ | _, _, Error(Nil) -> Ok(None)
    Partly(found:), _, _ -> Error(HalfInstalled(found:))
    Absent, _, _ -> Ok(list.first(versions) |> option.from_result)
    At(version), _, Ok(known) if version == known -> Ok(None)
    At(version), _, Ok(known) if version > known ->
      Error(NewerThanKnown(found: version, known:))
    At(version), Ok(oldest), _ if version < oldest ->
      Error(OlderThanKnown(found: version, oldest:))
    At(version), Ok(oldest), _ ->
      case list.find(versions, fn(each) { each.version == version + 1 }) {
        Ok(next) -> Ok(Some(next))
        Error(Nil) -> Error(OlderThanKnown(found: version, oldest:))
      }
  }
}

/// What `schema` holds of the library's tables, read on `conn`.
fn holding(
  conn: pog.Connection,
  schema: Schema,
) -> Result(Found, InstallError) {
  let failed = fn(error) { InstallFailed(describe(error)) }
  use relations <- result.try(
    pog.query(
      "SELECT c.relname::text FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = $1 AND starts_with(c.relname, 'shire_')
ORDER BY c.relname",
    )
    |> pog.parameter(pog.text(schema.name))
    |> pog.returning(decode.field(0, decode.string, decode.success))
    |> pog.execute(conn)
    |> result.map(fn(returned) { returned.rows })
    |> result.map_error(failed),
  )
  case relations, list.contains(relations, "shire_version") {
    [], _ -> Ok(Absent)
    _, False -> Ok(Partly(relations))
    _, True ->
      pog.query("SELECT version FROM " <> table(schema, "shire_version"))
      |> pog.returning(decode.field(0, decode.int, decode.success))
      |> pog.execute(conn)
      |> result.map(fn(returned) {
        case returned.rows {
          [version] -> At(version)
          _ -> Partly(relations)
        }
      })
      |> result.map_error(failed)
  }
}

/// Internal: `store`, expecting its tables at `version` instead of the
/// version this module reads and writes.
@internal
pub fn knowing(store: Store, version: Int) -> Store {
  Store(..store, knows: version)
}

fn installation(store: Store) -> Result(backend.Installation, Failure) {
  let found =
    pog.query("SELECT version FROM " <> table(store.schema, "shire_version"))
    |> pog.returning(decode.field(0, decode.int, decode.success))
    |> execute(store)
  case found {
    Ok(pog.Returned(rows: [version], ..)) if version == store.knows ->
      Ok(Installed)
    Ok(pog.Returned(rows: [version], ..)) ->
      Ok(NotInstalled(expected: store.knows, found: Some(version)))
    Ok(_) -> Ok(NotInstalled(expected: store.knows, found: None))
    // No such table, or no such schema.
    Error(pog.PostgresqlError(code: "42P01", ..))
    | Error(pog.PostgresqlError(code: "3F000", ..)) ->
      Ok(NotInstalled(expected: store.knows, found: None))
    Error(error) -> Error(StoreDown(describe(error)))
  }
}

// The version every write reads.

/// The statement `known`, first in every statement that writes outside a
/// transaction and in the first statement of every transaction that
/// writes: one row, `ok`, true when the tables are at the version this
/// copy reads and writes; at any other, reading it fails the statement,
/// so nothing of it is written, and says both versions (`describe`). The
/// statement reads it where `holds` stands, before any row is written: of
/// a statement with more than one write, in one that always runs, as the
/// statement fails whole. It costs no round trip.
///
/// Race-free against a step: a statement locks the tables it names before
/// it takes its snapshot, and keeps the locks until its transaction ends;
/// a step locks the version's table first of all, exclusively, until it
/// commits. So a transaction that read the version before a step began
/// commits before the step goes on, and the step upgrades what it wrote;
/// a statement that comes after waits for the step's commit, then reads
/// the version it recorded. No write at the version before is ever
/// committed after a step. The lock is shared by every write, and shared
/// locks never wait for each other; nothing is written to take one.
fn known(store: Store) -> String {
  let knows = int.to_string(store.knows)
  "SELECT CASE WHEN version = "
  <> knows
  <> " THEN true ELSE ('"
  <> refusing
  <> "the tables are at version ' || version || ', and this copy reads and writes version "
  <> knows
  <> "')::boolean END AS ok FROM "
  <> table(store.schema, "shire_version")
}

/// `known`, as the first part of a statement: `WITH known AS (...)`.
fn with_known(store: Store) -> String {
  "WITH known AS (" <> known(store) <> ")"
}

/// What `known`'s refusal begins with.
const refusing = "shire refuses: "

/// Where a write reads `known`: true, or its statement fails.
const holds = "(SELECT ok FROM known)"

// Connections.

/// What one try of an operation on a connection of a pool came to.
type Try(a) {
  /// The connection turned out closed before anything of the operation
  /// reached the database.
  Dead
  Came(a)
}

/// The one way every operation of this backend gets a connection, a turn
/// and a read alike: `attempt` checks one out of the pool and runs the
/// operation on it. pgo 0.20 keeps a connection the server closed among
/// its pool's idle connections for good, and answers each statement on it
/// at once with a closed socket; an attempt that met that before anything
/// of the operation reached the database is made again, on another
/// checkout, a millisecond later. `gave_up` is the answer when the third
/// attempt meets a dead connection too.
///
/// Why a millisecond, and why three: the pool hands out first the idle
/// connection checked back in earliest, by the millisecond, and of two
/// checked in within the same millisecond, the older one, which is the
/// dead one. So an attempt made at once meets the dead connection again,
/// and one a millisecond later may still, if the live one was checked in
/// within the millisecond the dead one first was; the one after that meets
/// the live one.
fn connected(attempt: fn() -> Try(a), gave_up: fn() -> a) -> a {
  connected_within(attempt, 3, gave_up)
}

fn connected_within(
  attempt: fn() -> Try(a),
  attempts: Int,
  gave_up: fn() -> a,
) -> a {
  case attempt(), attempts {
    Came(done), _ -> done
    Dead, 1 -> gave_up()
    Dead, _ -> {
      process.sleep(1)
      connected_within(attempt, attempts - 1, gave_up)
    }
  }
}

/// One statement on the store's pool, outside any turn, through
/// `connected`: a read, which is always safe to make again; or a write
/// outside a turn, which is one statement and idempotent (see
/// `shire/backend`), so making it again is safe whatever of the first
/// reached the database. A closed socket is what pog reads as a timeout:
/// its own timeout is the pool's checkout, `ConnectionUnavailable`.
fn execute(
  query: pog.Query(a),
  store: Store,
) -> Result(pog.Returned(a), pog.QueryError) {
  connected(
    fn() {
      case pog.execute(query, store.connection) {
        Error(pog.QueryTimeout) -> Dead
        done -> Came(done)
      }
    },
    fn() { Error(pog.QueryTimeout) },
  )
}

/// How far the work of one try of a transaction got, sent to the process
/// that runs it.
type Stage {
  /// BEGIN was answered and the work began.
  Began
  /// The work's first statement found the connection closed.
  FoundClosed
}

/// What a transaction's try came to: its result, or the reason it crashed.
type Transacted(a) =
  Result(Result(a, pog.TransactionError(Stop)), String)

/// One try of `work` in a transaction on a connection of the store's pool,
/// for `connected`: `Dead` when the connection turned out closed at BEGIN,
/// or at the work's first statement (the work stops with `Closed`).
fn transaction(
  store: Store,
  work: fn(pog.Connection) -> Result(a, Stop),
) -> Try(Transacted(a)) {
  let stages = process.new_subject()
  let ran =
    rescue(fn() {
      pog.transaction(store.connection, fn(conn) {
        process.send(stages, Began)
        let done = work(conn)
        case done {
          Error(Closed) -> process.send(stages, FoundClosed)
          _ -> Nil
        }
        done
      })
    })
  let began = process.receive(stages, 0)
  let closed = process.receive(stages, 0)
  case ran, began, closed {
    _, _, Ok(FoundClosed) -> Dead
    Ok(Error(pog.TransactionQueryError(pog.QueryTimeout))), Error(Nil), _ ->
      Dead
    _, _, _ -> Came(ran)
  }
}

/// `work`, as `transaction` runs it, through `connected`.
fn transacted(
  store: Store,
  work: fn(pog.Connection) -> Result(a, Stop),
) -> Transacted(a) {
  connected(fn() { transaction(store, work) }, fn() {
    Ok(Error(pog.TransactionQueryError(pog.QueryTimeout)))
  })
}

// A query.

/// `read`, with a handle on a connection of the store's pool that it
/// reads with, in a transaction of its own got through `connected`: so a
/// read of an author's storage is cured of a dead connection as a turn
/// is.
fn query(
  store: Store,
  partition: Partition,
  read: fn(Dynamic) -> Dynamic,
) -> Result(#(Dynamic, backend.Standing), Failure) {
  case
    transacted(store, fn(conn) {
      // One moment for every statement after this one.
      use _ <- result.try(
        pog.query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
        |> pog.execute(conn)
        |> result.map_error(fn(error) {
          case error {
            pog.QueryTimeout -> Closed
            error -> Failed(Unanswered(describe(error)))
          }
        }),
      )
      use standing <- result.try(
        standing(conn, store, partition)
        |> result.map_error(fn(failure) { Failed(Unanswered(failure.reason)) }),
      )
      use owed <- result.try(
        owed_query(store, Some(partition))
        |> pog.execute(conn)
        |> result.map(fn(returned) {
          list.map(returned.rows, fn(row) { row.1 })
        })
        |> result.map_error(fn(error) { Failed(Unanswered(describe(error))) }),
      )
      let standing = backend.Standing(..standing, owed:)
      Ok(#(
        read(
          to_dynamic(PostgresTurn(
            conn,
            store.schema,
            store.state_machine,
            partition,
            False,
          )),
        ),
        standing,
      ))
    })
  {
    Ok(Ok(done)) -> Ok(done)
    Ok(Error(pog.TransactionQueryError(error))) ->
      Error(StoreDown(describe(error)))
    Ok(Error(pog.TransactionRolledBack(Failed(failure)))) ->
      Error(StoreDown(turn_failure_reason(failure)))
    Ok(Error(pog.TransactionRolledBack(_))) ->
      Error(StoreDown("the query's transaction rolled back"))
    Error(reason) -> Error(StoreDown(reason))
  }
}

/// How a partition stands: its count of turns and its armed timer rows,
/// in one statement.
fn standing(
  conn: pog.Connection,
  store: Store,
  partition: Partition,
) -> Result(backend.Standing, Failure) {
  pog.query(
    "SELECT coalesce((SELECT turns FROM "
    <> table(store.schema, "shire_partitions")
    <> " WHERE state_machine = $2 AND partition = $1), 0), t.signal, "
    <> micros("t.due")
    <> ", t.generation, t.status, t.root, t.depth
FROM (SELECT 1) AS one LEFT JOIN "
    <> table(store.schema, "shire_timers")
    <> " t ON t.state_machine = $2 AND t.partition = $1 AND t.status = 'armed'
ORDER BY t.signal",
  )
  |> pog.parameter(pog.text(contract.partition_text(partition)))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning({
    use turns <- decode.field(0, decode.int)
    use signal <- decode.field(1, decode.optional(decode.string))
    case signal {
      None -> decode.success(#(turns, None))
      Some(_) ->
        timer_decoder_from(1) |> decode.map(fn(timer) { #(turns, Some(timer)) })
    }
  })
  |> pog.execute(conn)
  |> result.map(fn(returned) {
    backend.Standing(
      turns: list.first(returned.rows)
        |> result.map(fn(row) { row.0 })
        |> result.unwrap(0),
      armed: list.filter_map(returned.rows, fn(row) {
        option.to_result(row.1, Nil)
      }),
      owed: [],
    )
  })
  |> result.map_error(query_failed)
}

// A turn.

/// How the work of a transaction stopped short of a commit.
type Stop {
  /// It failed: roll back and say why.
  Failed(TurnFailure)
  /// The connection turned out closed at the work's first statement:
  /// nothing of it reached the database.
  Closed
  /// The turn's work ended in `Rollback`: roll back and pass on what it
  /// carried.
  RolledBack(carried: Dynamic)
}

/// What the transaction's callback says it reached, sent to the turn's
/// own process: a commit about to be sent, or a stop.
type Reached {
  CommitSent
  Stopped(Stop)
}

fn turn(
  store: Store,
  partition: Partition,
  entry: Entry,
  work: fn(Session) -> #(Ending, Dynamic),
) -> Result(Dynamic, TurnFailure) {
  connected(
    fn() {
      let reached = process.new_subject()
      let tried =
        transaction(store, fn(conn) {
          case in_transaction(store, conn, partition, entry, work) {
            Ok(carried) -> {
              // From here on, the transaction's end is the commit.
              process.send(reached, CommitSent)
              Ok(carried)
            }
            Error(stop) -> {
              process.send(reached, Stopped(stop))
              Error(stop)
            }
          }
        })
      case tried {
        Dead -> Dead
        Came(ran) ->
          Came(ended(ran, process.receive(reached, 0) |> option.from_result))
      }
    },
    fn() { Error(Unanswered(describe(pog.QueryTimeout))) },
  )
}

fn ended(
  ran: Result(Result(Dynamic, pog.TransactionError(Stop)), String),
  reached: Option(Reached),
) -> Result(Dynamic, TurnFailure) {
  case ran, reached {
    Ok(Ok(carried)), _ -> Ok(carried)
    _, Some(Stopped(Closed)) -> Error(Unanswered(describe(pog.QueryTimeout)))
    // The callback stopped; its rollback, if it failed, still wrote
    // nothing: a transaction that never commits is never written.
    _, Some(Stopped(Failed(failure))) -> Error(failure)
    _, Some(Stopped(RolledBack(carried))) -> Ok(carried)
    // The commit was sent: the database answered with an error, so it
    // rolled back; or it did not answer, and the outcome is unknown.
    Ok(Error(pog.TransactionQueryError(error))), Some(CommitSent) ->
      case answered(error) {
        True -> Error(Unanswered(describe(error)))
        False -> Error(OutcomeUnknown(shire.CommitUnanswered(describe(error))))
      }
    Error(reason), Some(CommitSent) ->
      Error(OutcomeUnknown(shire.CommitUnanswered(reason)))
    // The connection was not checked out, or BEGIN failed.
    Ok(Error(pog.TransactionQueryError(error))), None ->
      Error(Unanswered(describe(error)))
    Ok(Error(pog.TransactionRolledBack(_))), _ ->
      Error(Unanswered("the turn's transaction rolled back"))
    Error(reason), None -> Error(Unanswered(reason))
  }
}

/// Whether an error is the database's own answer, as opposed to no answer.
fn answered(error: pog.QueryError) -> Bool {
  case error {
    pog.PostgresqlError(..) | pog.ConstraintViolated(..) -> True
    _ -> False
  }
}

fn in_transaction(
  store: Store,
  conn: pog.Connection,
  partition: Partition,
  entry: Entry,
  work: fn(Session) -> #(Ending, Dynamic),
) -> Result(Dynamic, Stop) {
  use written <- result.try(lock(store, conn, partition, entry.guard))
  // A delivery's commit moves its reader's place past its line, and
  // deletes the open track of the delivery.
  let pass = fn() {
    case entry.guard {
      backend.Delivering(line:, ..) ->
        forgetting(pass_place(line), Deliver(store.state_machine, line))
        |> query_in(store)
        |> pog.execute(conn)
        |> result.replace(Nil)
        |> result.map_error(fn(error) { Failed(Unanswered(describe(error))) })
      _ -> Ok(Nil)
    }
  }
  // The record of the entry's id and the partition's timer rows, under
  // the lock, in one statement.
  use #(record, timers) <- result.try(
    recorded_with_timers(store, partition, entry.id)
    |> pog.execute(conn)
    |> result.map(fn(returned) {
      let #(records, timers) = list.unzip(returned.rows)
      #(
        option.values(records) |> list.first |> option.from_result,
        option.values(timers),
      )
    })
    |> result.map_error(fn(error) {
      case error {
        // A row of the partition's own that does not read fails the same
        // way on every try: counted and parked, not tried for ever.
        pog.UnexpectedResultType(_) ->
          Failed(TurnCrashed(
            "a record or timer row of the partition does not read",
          ))
        _ -> Failed(Unanswered(describe(error)))
      }
    }),
  )
  let session =
    Session(
      native: to_dynamic(PostgresTurn(
        conn,
        store.schema,
        store.state_machine,
        partition,
        True,
      )),
      record:,
      timers:,
      owed: fn() {
        owed_query(store, Some(partition))
        |> pog.execute(conn)
        |> result.map(fn(returned) {
          list.map(returned.rows, fn(row) { row.1 })
        })
        |> result.map_error(query_failed)
      },
    )
  let done = rescue(fn() { work(session) })
  case done {
    Error(reason) -> Error(Failed(TurnCrashed(reason)))
    Ok(#(Rollback, carried)) -> Error(RolledBack(carried))
    Ok(#(Seen, carried)) -> {
      use _ <- result.try(pass())
      Ok(carried)
    }
    Ok(#(Commit(record:, lines:, timers:, owes:, settled:), carried)) -> {
      // These statements come after everything the storage did: if one
      // of its statements failed and the error was swallowed, the
      // transaction is aborted and these fail too, so it is never
      // reported as committed.
      // The place moves in the statement that writes the record.
      use _ <- result.try(write_record(
        conn,
        store,
        partition,
        record,
        written,
        lines,
        owes,
        settled,
        entry.guard,
      ))
      use _ <- result.try(
        list.try_each(timers, fn(change) {
          change_timer(conn, store, partition, change, fn(due) {
            backend.arming_chain(store.state_machine, partition, record, due)
          })
        }),
      )
      Ok(carried)
    }
  }
}

/// Take the partition's row lock, waiting at most the store's budget, and
/// read how many lines it wrote; only if the tables are at the version
/// this copy knows (`known`, read first: a turn at another version is
/// refused) and `guard` holds, read in the same statement (`NotOffered`
/// if not). The budget is set inside this
/// statement: no extra round trip, and a timeout means the lock was never
/// taken. The lock writes no version of an existing row.
fn lock(
  store: Store,
  conn: pog.Connection,
  partition: Partition,
  guard: backend.Guard,
) -> Result(Int, Stop) {
  // The state machine is the statement's last value.
  let #(condition, values) = case guard {
    backend.Unguarded -> #(fn(_) { "true" }, [])
    backend.Delivering(line:, now:) | backend.Hearing(line:, now:) -> #(
      fn(machine) {
        "EXISTS (SELECT 1 FROM "
        <> table(store.schema, "shire_places")
        <> " WHERE state_machine = "
        <> machine
        <> " AND source = $3 AND partition = $4 AND head = $5 AND "
        <> ready_sql("$6")
        <> ")"
      },
      [
        pog.text(contract.name_text(line.of)),
        pog.text(contract.partition_text(line.partition)),
        pog.int(line.seq),
        pog.timestamp(now),
      ],
    )
    backend.Firing(timer:, now:) -> #(
      fn(machine) {
        "EXISTS (SELECT 1 FROM "
        <> table(store.schema, "shire_timers")
        <> " WHERE state_machine = "
        <> machine
        <> " AND partition = $1 AND signal = $3 AND generation = $4
  AND status = 'armed' AND due <= $5 AND "
        <> ready_sql("$5")
        <> ")"
      },
      [pog.text(timer.signal), pog.int(timer.generation), pog.timestamp(now)],
    )
    backend.Storing(call) -> #(
      fn(machine) {
        "EXISTS (SELECT 1 FROM "
        <> table(store.schema, "shire_calls")
        <> " WHERE state_machine = "
        <> machine
        <> " AND partition = $1 AND seq = $3)"
      },
      [pog.int(call.seq)],
    )
  }
  let machine = "$" <> int.to_string(list.length(values) + 3)
  // A new partition's row is created here, and the lock is the creator's
  // until it commits; an existing row is locked, not written: the turn's
  // commit writes it once. A row another turn created after this
  // statement's snapshot is invisible to it (`NULL`): it is locked by a
  // second statement.
  let row = fn(machine) {
    " FROM "
    <> table(store.schema, "shire_partitions")
    <> " WHERE state_machine = "
    <> machine
    <> " AND partition = $1 FOR NO KEY UPDATE"
  }
  let taken =
    list.fold(
      list.append(values, [pog.text(contract.name_text(store.state_machine))]),
      pog.query(
        with_known(store)
        <> ", offered AS (SELECT FROM (SELECT set_config('lock_timeout', $2, true)) AS budget
WHERE CASE WHEN "
        <> holds
        <> " THEN "
        <> condition(machine)
        <> " END), created AS (INSERT INTO "
        <> table(store.schema, "shire_partitions")
        <> " (state_machine, partition, written)
SELECT "
        <> machine
        <> ", $1, 0 FROM offered
ON CONFLICT (state_machine, partition) DO NOTHING
RETURNING written)
SELECT coalesce((SELECT written FROM created), (SELECT written"
        <> row(machine)
        <> ")) FROM offered",
      )
        |> pog.parameter(pog.text(contract.partition_text(partition)))
        |> pog.parameter(pog.text(int.to_string(store.lock_budget))),
      pog.parameter,
    )
    |> pog.returning(decode.field(
      0,
      decode.optional(decode.int),
      decode.success,
    ))
    |> pog.execute(conn)
  let taken = case taken {
    Ok(pog.Returned(rows: [None], ..)) ->
      pog.query("SELECT written" <> row("$2"))
      |> pog.parameter(pog.text(contract.partition_text(partition)))
      |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
      |> pog.returning(decode.field(0, decode.int, decode.success))
      |> pog.execute(conn)
      |> result.map(fn(returned) {
        pog.Returned(..returned, rows: list.map(returned.rows, Some))
      })
    taken -> taken
  }
  case taken, guard {
    Ok(pog.Returned(rows: [Some(written)], ..)), _ -> Ok(written)
    Ok(_), backend.Unguarded ->
      Error(Failed(Unanswered("the partition's lock row was not returned")))
    Ok(_), _ -> Error(Failed(backend.NotOffered))
    Error(pog.PostgresqlError(code: "55P03", ..)), _ ->
      Error(Failed(LockNotTaken))
    // pgo 0.20 answers a statement on a connection the server closed while
    // it was idle at once, with a closed socket, which pog reads as a
    // timeout.
    Error(pog.QueryTimeout), _ -> Error(Closed)
    Error(error), _ -> Error(Failed(Unanswered(describe(error))))
  }
}

fn write_record(
  conn: pog.Connection,
  store: Store,
  partition: Partition,
  record: Record,
  written: Int,
  lines: List(Line),
  owes: Option(backend.Owing),
  settled: List(backend.Settled),
  guard: backend.Guard,
) -> Result(Nil, Stop) {
  let Store(schema:, state_machine:, ..) = store
  let #(command, answer, refusal, origin, chain) = case record {
    backend.Decided(command:, outcome:, source:, ..) -> {
      let #(answer, refusal) = case outcome {
        backend.WasApplied(answer) -> #(Some(answer), None)
        backend.WasRefused(refusal) -> #(None, Some(refusal))
        backend.WasOwed -> #(None, None)
      }
      let #(origin, chain) = case source {
        backend.Direct(origin) -> #(Some(origin), None)
        backend.Derived(chain) -> #(None, Some(chain))
      }
      #(Some(command), answer, refusal, origin, chain)
    }
    backend.Noted(chain:, ..) -> #(None, None, None, None, Some(chain))
  }
  let record_values = [
    pog.text(contract.partition_text(partition)),
    pog.text(contract.id_key(record.id)),
    pog.nullable(pog.text, command),
    pog.nullable(pog.text, answer),
    pog.nullable(pog.text, refusal),
    pog.nullable(pog.text, origin),
    pog.nullable(
      pog.text,
      option.map(chain, fn(chain) { root_key(chain.root) }),
    ),
    pog.timestamp(backend.recorded_at(record)),
    pog.nullable(pog.int, option.map(chain, fn(chain) { chain.depth })),
    // $10: the state machine, in every row this statement writes.
    pog.text(contract.name_text(state_machine)),
  ]
  let chain = backend.lines_chain(state_machine, partition, record)
  // The answer lines of what the turn settles come after its own, each in
  // its ask's chain.
  let lines =
    list.append(
      list.map(lines, fn(line) { #(line, chain) }),
      list.filter_map(settled, fn(one) {
        backend.settled_line(one) |> option.to_result(Nil)
      }),
    )
  let insert_record =
    "INSERT INTO "
    <> table(schema, "shire_records")
    <> " (state_machine, partition, id, command, answer, refusal, origin, root, at, depth) VALUES ($10, $1, $2, $3, $4, $5, $6, $7, $8, $9)"
  let count_turn =
    "UPDATE "
    <> table(schema, "shire_partitions")
    <> " SET turns = turns + 1 WHERE state_machine = $10 AND partition = $1"
  let #(sql, values) = case lines {
    [] -> #(
      "WITH counted AS (" <> count_turn <> ") " <> insert_record,
      record_values,
    )
    _ -> {
      let count = list.length(lines)
      let rows =
        list.index_map(lines, fn(line, index) {
          let base = 12 + index * 13
          let values = line_values(written + index + 1, line.0, line.1)
          let placeholders =
            list.index_map(values, fn(_, i) { "$" <> int.to_string(base + i) })
          #("($10, $1, " <> string.join(placeholders, ", ") <> ", $8)", values)
        })
      #(
        "WITH counted AS (UPDATE "
          <> table(schema, "shire_partitions")
          <> " SET written = $11, turns = turns + 1 WHERE state_machine = $10 AND partition = $1), recorded AS ("
          <> insert_record
          <> ") INSERT INTO "
          <> table(schema, "shire_outbox")
          <> " (state_machine, partition, seq, cause, kind, addressee, name, topic, to_partition, ask_seq, outside, reply, body, root, depth, at) VALUES "
          <> string.join(list.map(rows, fn(row) { row.0 }), ", "),
        list.flatten([
          record_values,
          [pog.int(written + count)],
          list.flat_map(rows, fn(row) { row.1 }),
        ]),
      )
    }
  }
  // Each call written gets its row: `WITH called AS (INSERT ...)`.
  let calls =
    list.index_map(lines, fn(line, index) {
      case { line.0 }.message {
        backend.Call(..) -> Ok(written + index + 1)
        _ -> Error(Nil)
      }
    })
    |> result.values
  let #(sql, values) = case calls {
    [] -> #(sql, values)
    _ -> {
      let n = list.length(values)
      #(
        with(
          "called",
          "INSERT INTO "
            <> table(schema, "shire_calls")
            <> " (state_machine, partition, seq, at) SELECT $10, $1, s, $8 FROM unnest($"
            <> int.to_string(n + 1)
            <> "::bigint[]) AS s",
          sql,
        ),
        list.append(values, [pog.array(pog.int, calls)]),
      )
    }
  }
  // The answer the record's command is owed: `WITH owing AS (INSERT ...)`.
  let #(sql, values) = case owes {
    None -> #(sql, values)
    Some(owing) -> {
      let n = list.length(values)
      let at = fn(i) { "$" <> int.to_string(n + i) }
      #(
        with(
          "owing",
          "INSERT INTO "
            <> table(schema, "shire_owed")
            <> " (state_machine, partition, id, n, command, asked, since) VALUES ($10, $1, $2, nextval('"
            <> table(schema, "shire_owed_order")
            <> "'), $3, "
            <> at(1)
            <> ", $8)",
          sql,
        ),
        list.append(values, [pog.nullable(pog.text, asked_key(owing))]),
      )
    }
  }
  // The answers settled: each record answered, and owed no more, its row
  // deleted, in `WITH answered AS (UPDATE ...), unowed AS (DELETE ...)`.
  let #(sql, values) = case settled {
    [] -> #(sql, values)
    _ -> {
      let n = list.length(values)
      let ids = "$" <> int.to_string(n + 1)
      let answers = "$" <> int.to_string(n + 2)
      #(
        with(
          "unowed",
          "DELETE FROM "
            <> table(schema, "shire_owed")
            <> " WHERE state_machine = $10 AND partition = $1 AND id = ANY("
            <> ids
            <> "::text[])",
          with(
            "answered",
            "UPDATE "
              <> table(schema, "shire_records")
              <> " AS r SET answer = s.answer FROM unnest("
              <> ids
              <> "::text[], "
              <> answers
              <> "::text[]) AS s (id, answer) WHERE r.state_machine = $10 AND r.partition = $1 AND r.id = s.id AND r.answer IS NULL AND r.refusal IS NULL",
            sql,
          ),
        ),
        list.append(values, [
          pog.array(
            pog.text,
            list.map(settled, fn(one) { contract.id_key(one.owing.id) }),
          ),
          pog.array(pog.text, list.map(settled, fn(one) { one.answer })),
        ]),
      )
    }
  }
  // The call whose result this turn stores is done: its row is deleted.
  let #(sql, values) = case guard {
    backend.Storing(call) -> {
      let n = list.length(values)
      #(
        with(
          "stored",
          "DELETE FROM "
            <> table(schema, "shire_calls")
            <> " WHERE state_machine = $10 AND partition = $1 AND seq = $"
            <> int.to_string(n + 1),
          sql,
        ),
        list.append(values, [pog.int(call.seq)]),
      )
    }
    _ -> #(sql, values)
  }
  // The work the turn passes (its delivery, its firing, its call's result
  // stored) loses its open track: `WITH forgotten AS (DELETE ...)`.
  let #(sql, values) = case passes(state_machine, guard) {
    None -> #(sql, values)
    Some(work) -> {
      let n = list.length(values)
      #(
        with(
          "forgotten",
          forget_sql(table(schema, "shire_tracks"), "$10", n + 1),
          sql,
        ),
        list.append(values, [pog.text(work_key(work))]),
      )
    }
  }
  // The reader's place passes the line delivered, as a statement of its
  // own put before the rest: `WITH passed AS (UPDATE ...)`.
  let passing = case guard {
    backend.Delivering(line:, ..) -> Some(line)
    _ -> None
  }
  let #(sql, values) = case passing {
    None -> #(sql, values)
    Some(line) -> {
      let #(update, passed) = pass_place(line)
      let n = list.length(values)
      let update =
        update
        |> string.replace("{places}", table(schema, "shire_places"))
        |> string.replace("$1", "{line source}")
        |> string.replace("$2", "{line partition}")
        |> string.replace("$3", "{line seq}")
        |> string.replace("{line source}", "$" <> int.to_string(n + 1))
        |> string.replace("{line partition}", "$" <> int.to_string(n + 2))
        |> string.replace("{line seq}", "$" <> int.to_string(n + 3))
        |> string.replace("{machine}", "$10")
      let sql = case string.starts_with(sql, "WITH ") {
        True ->
          "WITH passed AS (" <> update <> "), " <> string.drop_start(sql, 5)
        False -> "WITH passed AS (" <> update <> ") " <> sql
      }
      #(sql, list.append(values, passed))
    }
  }
  list.fold(values, pog.query(sql), pog.parameter)
  |> pog.execute(conn)
  |> result.replace(Nil)
  |> result.map_error(fn(error) { Failed(Unanswered(describe(error))) })
}

/// The values of a line's row after its partition: seq, cause, kind,
/// addressee, name, topic, to_partition, ask_seq, outside, reply, body,
/// root, depth.
fn line_values(seq: Int, line: Line, chain: Chain) -> List(pog.Value) {
  let text = fn(value) { pog.nullable(pog.text, value) }
  let int = fn(value) { pog.nullable(pog.int, value) }
  let #(
    kind,
    addressee,
    name,
    topic,
    to_partition,
    ask_seq,
    reply,
    outside,
    body,
  ) = case line.message {
    backend.Fact(of:, kind:, body:) -> #(
      "fact",
      None,
      Some(contract.name_text(of)),
      Some(kind),
      None,
      None,
      None,
      None,
      body,
    )
    backend.Tell(to:, partition:, body:) -> #(
      "tell",
      Some(contract.name_text(to)),
      None,
      None,
      Some(contract.partition_text(partition)),
      None,
      None,
      None,
      body,
    )
    backend.Ask(to:, partition:, body:) -> #(
      "ask",
      Some(contract.name_text(to)),
      None,
      None,
      Some(contract.partition_text(partition)),
      None,
      None,
      None,
      body,
    )
    backend.Answer(ask:, came:) -> {
      let #(reply, body) = case came {
        contract.Answered(body) -> #("answered", body)
        contract.Refused(body) -> #("refused", body)
        contract.PassedOver(by:, because:) -> #(
          "passed-over",
          fields([by, because]),
        )
      }
      #(
        "answer",
        Some(contract.name_text(ask.of)),
        None,
        None,
        Some(contract.partition_text(ask.partition)),
        Some(ask.seq),
        Some(reply),
        None,
        body,
      )
    }
    backend.Call(outside:, body:) -> #(
      "call",
      None,
      None,
      None,
      None,
      None,
      None,
      Some(outside),
      body,
    )
  }
  [
    pog.int(seq),
    pog.text(contract.id_key(line.cause)),
    pog.text(kind),
    text(addressee),
    text(name),
    text(topic),
    text(to_partition),
    int(ask_seq),
    text(outside),
    pog.nullable(pog.text, reply),
    pog.text(body),
    pog.text(root_key(chain.root)),
    pog.int(chain.depth),
  ]
}

fn change_timer(
  conn: pog.Connection,
  store: Store,
  partition: Partition,
  change: TimerChange,
  chain: fn(Timestamp) -> Chain,
) -> Result(Nil, Stop) {
  let schema = store.schema
  let machine = pog.text(contract.name_text(store.state_machine))
  // The instance a change disarms or replaces can never fire: the track
  // of its firing, open or parked, goes in the same statement, after the
  // timer's row is written (the order `act` locks them in). A track a
  // person skipped stays. `$key` is the firing's work key but for its
  // instance's number.
  let forget = fn(changed: String, generation: String, machine: String, key) {
    " DELETE FROM "
    <> table(schema, "shire_tracks")
    <> " AS k USING "
    <> changed
    <> " WHERE k.state_machine = "
    <> machine
    <> " AND k.status <> 'skipped' AND k.work = "
    <> key
    <> " || length(("
    <> generation
    <> ")::text) || ':' || ("
    <> generation
    <> ")::text"
  }
  let fire_key = fn(signal) {
    pog.text(
      fields([
        "fire",
        contract.name_text(store.state_machine),
        contract.partition_text(partition),
        signal,
      ]),
    )
  }
  let query = case change {
    backend.Arm(signal:, due:) -> {
      let chain = chain(due)
      pog.query(
        "WITH armed AS (INSERT INTO "
        <> table(schema, "shire_timers")
        <> " AS t (state_machine, partition, signal, due, generation, status, root, depth)
VALUES ($6, $1, $2, $3, 1, 'armed', $4, $5)
ON CONFLICT (state_machine, partition, signal) DO UPDATE
SET due = excluded.due, generation = t.generation + 1, status = 'armed',
  root = excluded.root, depth = excluded.depth, "
        <> free_sql
        <> " RETURNING generation)"
        <> forget("armed", "armed.generation - 1", "$6", "$7"),
      )
      |> pog.parameter(pog.text(contract.partition_text(partition)))
      |> pog.parameter(pog.text(signal))
      |> pog.parameter(pog.timestamp(due))
      |> pog.parameter(pog.text(root_key(chain.root)))
      |> pog.parameter(pog.int(chain.depth))
      |> pog.parameter(machine)
      |> pog.parameter(fire_key(signal))
    }
    backend.Disarm(signal:) ->
      pog.query(
        "WITH disarmed AS (UPDATE "
        <> table(schema, "shire_timers")
        <> " SET status = 'disarmed', "
        <> free_sql
        <> " WHERE state_machine = $3 AND partition = $1 AND signal = $2
RETURNING generation)"
        <> forget("disarmed", "disarmed.generation", "$3", "$4"),
      )
      |> pog.parameter(pog.text(contract.partition_text(partition)))
      |> pog.parameter(pog.text(signal))
      |> pog.parameter(machine)
      |> pog.parameter(fire_key(signal))
    backend.Spend(signal:, generation:) ->
      spend_timer(partition, signal, generation) |> query_in(store)
  }
  pog.execute(query, conn)
  |> result.replace(Nil)
  |> result.map_error(fn(error) { Failed(Unanswered(describe(error))) })
}

/// The statement that reads what a partition recorded under an id.
fn recorded_query(
  store: Store,
  partition: Partition,
  id: Id,
) -> pog.Query(Record) {
  pog.query(
    "SELECT "
    <> record_select()
    <> " FROM "
    <> table(store.schema, "shire_records")
    <> " WHERE state_machine = $3 AND partition = $1 AND id = $2",
  )
  |> pog.parameter(pog.text(contract.partition_text(partition)))
  |> pog.parameter(pog.text(contract.id_key(id)))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning(record_decoder(id))
}

/// The statement that reads what a partition recorded under an id, as
/// `recorded_query`, and its timer rows, whatever their status, in the
/// order of their keys: a row for each timer row, or one if there is none,
/// each with the record, if any.
fn recorded_with_timers(
  store: Store,
  partition: Partition,
  id: Id,
) -> pog.Query(#(Option(Record), Option(Timer))) {
  pog.query(
    "SELECT r.*, t.* FROM (SELECT 1) AS one LEFT JOIN (SELECT "
    <> record_select()
    <> " FROM "
    <> table(store.schema, "shire_records")
    <> " WHERE state_machine = $3 AND partition = $1 AND id = $2) AS r ON true LEFT JOIN (SELECT "
    <> timer_columns
    <> " FROM "
    <> table(store.schema, "shire_timers")
    <> " WHERE state_machine = $3 AND partition = $1) AS t ON true ORDER BY t.signal",
  )
  |> pog.parameter(pog.text(contract.partition_text(partition)))
  |> pog.parameter(pog.text(contract.id_key(id)))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning({
    // The timer's columns follow the record's.
    let timer_at = list.length(record_columns)
    use record <- decode.then(present(0, record_decoder(id)))
    use timer <- decode.map(present(timer_at, timer_decoder_from(timer_at)))
    #(record, timer)
  })
}

/// What `decoder` reads of a row, if the column at `at` is not null.
fn present(at: Int, decoder: Decoder(a)) -> Decoder(Option(a)) {
  use there <- decode.then(decode.at([at], decode.optional(decode.dynamic)))
  case there {
    None -> decode.success(None)
    Some(_) -> decode.map(decoder, Some)
  }
}

/// What `recorded_query` found.
fn recorded(
  found: Result(pog.Returned(Record), pog.QueryError),
) -> Result(Option(Record), Failure) {
  case found {
    Ok(pog.Returned(rows: [record, ..], ..)) -> Ok(Some(record))
    Ok(_) -> Ok(None)
    Error(error) -> Error(StoreDown(describe(error)))
  }
}

/// A record's source from its columns: an origin, or a chain.
fn source_decoded(
  origin: Option(String),
  root: Option(String),
  depth: Option(Int),
  then: fn(backend.Source) -> a,
) -> Decoder(a) {
  case origin, root, depth {
    Some(origin), None, None -> decode.success(then(backend.Direct(origin)))
    None, Some(root), Some(depth) ->
      case root_from_key(root) {
        Ok(root) -> decode.success(then(backend.Derived(Chain(root, depth))))
        Error(Nil) ->
          decode.failure(then(backend.Direct("")), "a record's root")
      }
    _, _, _ -> decode.failure(then(backend.Direct("")), "a record's source")
  }
}

/// The columns of a record, its id first, as `record_decoder` reads them.
const record_columns = [
  "id", "command", "answer", "refusal", "origin", "root",
  "(extract(epoch FROM at) * 1000000)::bigint", "depth",
]

/// The columns of a record, as a statement selects them.
fn record_select() -> String {
  string.join(record_columns, ", ")
}

/// A record of `id` from its columns (`record_columns`).
fn record_decoder(id: Id) -> Decoder(Record) {
  use command <- decode.field(1, decode.optional(decode.string))
  use answer <- decode.field(2, decode.optional(decode.string))
  use refusal <- decode.field(3, decode.optional(decode.string))
  use origin <- decode.field(4, decode.optional(decode.string))
  use root <- decode.field(5, decode.optional(decode.string))
  use at <- decode.field(6, micros_decoder())
  use depth <- decode.field(7, decode.optional(decode.int))
  let outcome = case answer, refusal {
    Some(answer), None -> Ok(backend.WasApplied(answer))
    None, Some(refusal) -> Ok(backend.WasRefused(refusal))
    None, None -> Ok(backend.WasOwed)
    _, _ -> Error(Nil)
  }
  case command, outcome {
    Some(command), Ok(outcome) ->
      source_decoded(origin, root, depth, fn(source) {
        backend.Decided(id:, command:, outcome:, source:, at:)
      })
    // A turn that decided no command: it stands in a chain.
    None, Ok(backend.WasOwed) ->
      case origin, option.map(root, root_from_key), depth {
        None, Some(Ok(root)), Some(depth) ->
          decode.success(backend.Noted(id:, at:, chain: Chain(root, depth)))
        _, _, _ -> decode.failure(unread_record(id, at), "a record noted")
      }
    _, _ -> decode.failure(unread_record(id, at), "a record's outcome")
  }
}

/// The record that stands for one that did not decode.
fn unread_record(id: Id, at: Timestamp) -> Record {
  backend.Noted(
    id:,
    at:,
    chain: Chain(Root(contract.name(""), contract.partition(""), id), 0),
  )
}

/// The answers owed of one partition, or of every partition, each with
/// its partition, in the order of the partitions' keys and then in the
/// order owed.
fn owed_query(
  store: Store,
  partition: Option(Partition),
) -> pog.Query(#(Partition, backend.Owing)) {
  let #(condition, values) = case partition {
    Some(partition) -> #(" WHERE state_machine = $1 AND partition = $2", [
      pog.text(contract.partition_text(partition)),
    ])
    None -> #(" WHERE state_machine = $1", [])
  }
  list.fold(
    [pog.text(contract.name_text(store.state_machine)), ..values],
    pog.query(
      "SELECT partition, id, command, asked, "
      <> micros("since")
      <> " FROM "
      <> table(store.schema, "shire_owed")
      <> condition
      <> " ORDER BY partition, n",
    ),
    pog.parameter,
  )
  |> pog.returning(owing_decoder())
}

fn owing_decoder() -> Decoder(#(Partition, backend.Owing)) {
  use partition <- decode.field(0, decode.string)
  use id <- decode.field(1, decode.string)
  use command <- decode.field(2, decode.string)
  use asked <- decode.field(3, decode.optional(decode.string))
  use since <- decode.field(4, micros_decoder())
  let owing = {
    use id <- result.try(backend.id_from_key(id))
    case asked {
      None -> Ok(backend.OwedToCaller(id:, command:, since:))
      Some(asked) -> {
        use parts <- result.try(from_fields(asked))
        case parts {
          [of, at, seq, root, depth] -> {
            use seq <- result.try(int.parse(seq))
            use depth <- result.try(int.parse(depth))
            use root <- result.map(root_from_key(root))
            backend.OwedToAsk(
              id:,
              command:,
              since:,
              ask: LineId(contract.name(of), contract.partition(at), seq),
              chain: Chain(root:, depth:),
            )
          }
          _ -> Error(Nil)
        }
      }
    }
  }
  case owing {
    Ok(owing) -> decode.success(#(contract.partition(partition), owing))
    Error(Nil) ->
      decode.failure(
        #(
          contract.partition(partition),
          backend.OwedToCaller(contract.id(id), command, since),
        ),
        "an answer owed",
      )
  }
}

/// The ask an answer is owed to, as one text, if it is owed to an ask.
fn asked_key(owing: backend.Owing) -> Option(String) {
  case owing {
    backend.OwedToAsk(ask:, chain:, ..) ->
      Some(
        fields([
          contract.name_text(ask.of),
          contract.partition_text(ask.partition),
          int.to_string(ask.seq),
          root_key(chain.root),
          int.to_string(chain.depth),
        ]),
      )
    backend.OwedToCaller(..) -> None
  }
}

/// A timer row from its columns: signal, due, generation, status, root,
/// depth.
fn timer_decoder() -> Decoder(Timer) {
  timer_decoder_from(0)
}

/// A timer row from its columns, the first at `first`.
fn timer_decoder_from(first: Int) -> Decoder(Timer) {
  use signal <- decode.field(first, decode.string)
  use due <- decode.field(first + 1, micros_decoder())
  use generation <- decode.field(first + 2, decode.int)
  use status <- decode.field(first + 3, decode.string)
  use root <- decode.field(first + 4, decode.string)
  use depth <- decode.field(first + 5, decode.int)
  let status = case status {
    "armed" -> Ok(backend.Armed)
    "disarmed" -> Ok(backend.Disarmed)
    "fired" -> Ok(backend.Fired)
    _ -> Error(Nil)
  }
  case status, root_from_key(root) {
    Ok(status), Ok(root) ->
      decode.success(Timer(signal, due, generation, status, Chain(root, depth)))
    _, _ ->
      decode.failure(
        Timer(
          signal,
          due,
          generation,
          backend.Armed,
          Chain(
            Root(contract.name(""), contract.partition(""), contract.id("")),
            depth,
          ),
        ),
        "a timer row",
      )
  }
}

// Lines.

/// The columns of a timer row, as `timer_decoder` reads them.
const timer_columns =
  "signal, (extract(epoch FROM due) * 1000000)::bigint, generation, status, root, depth"

const line_columns =
  "partition, seq, cause, kind, addressee, name, topic, to_partition, ask_seq, outside, reply, body, root, tx, (extract(epoch FROM at) * 1000000)::bigint, depth"

/// A line of `source`'s outbox, from its columns (`line_columns`).
fn line_decoder(source: Name) -> Decoder(Stored) {
  use partition <- decode.field(0, decode.string)
  use seq <- decode.field(1, decode.int)
  use cause <- decode.field(2, decode.string)
  use kind <- decode.field(3, decode.string)
  use addressee <- decode.field(4, decode.optional(decode.string))
  use name <- decode.field(5, decode.optional(decode.string))
  use topic <- decode.field(6, decode.optional(decode.string))
  use to_partition <- decode.field(7, decode.optional(decode.string))
  use ask_seq <- decode.field(8, decode.optional(decode.int))
  use outside <- decode.field(9, decode.optional(decode.string))
  use reply <- decode.field(10, decode.optional(decode.string))
  use body <- decode.field(11, decode.string)
  use root <- decode.field(12, decode.string)
  use tx <- decode.field(13, decode.int)
  use at <- decode.field(14, micros_decoder())
  use depth <- decode.field(15, decode.int)
  let id = LineId(of: source, partition: contract.partition(partition), seq:)
  let message = case kind, addressee, name, topic, to_partition, ask_seq {
    "fact", _, Some(of), Some(topic), None, _ ->
      Ok(backend.Fact(of: contract.name(of), kind: topic, body:))
    "tell", Some(to), _, _, Some(partition), _ ->
      Ok(backend.Tell(
        to: contract.name(to),
        partition: contract.partition(partition),
        body:,
      ))
    "ask", Some(to), _, _, Some(partition), _ ->
      Ok(backend.Ask(
        to: contract.name(to),
        partition: contract.partition(partition),
        body:,
      ))
    "answer", Some(asker), _, _, Some(partition), Some(seq) -> {
      let ask =
        LineId(
          of: contract.name(asker),
          partition: contract.partition(partition),
          seq:,
        )
      case reply, from_fields(body) {
        Some("answered"), _ ->
          Ok(backend.Answer(ask:, came: contract.Answered(body)))
        Some("refused"), _ ->
          Ok(backend.Answer(ask:, came: contract.Refused(body)))
        Some("passed-over"), Ok([by, because]) ->
          Ok(backend.Answer(ask:, came: contract.PassedOver(by:, because:)))
        _, _ -> Error(Nil)
      }
    }
    "call", _, _, _, _, _ ->
      case outside {
        Some(outside) -> Ok(backend.Call(outside:, body:))
        None -> Error(Nil)
      }
    _, _, _, _, _, _ -> Error(Nil)
  }
  case message, backend.id_from_key(cause), root_from_key(root) {
    Ok(message), Ok(cause), Ok(root) ->
      decode.success(Stored(
        id:,
        cause:,
        chain: Chain(root:, depth:),
        message:,
        tx:,
        at:,
      ))
    _, _, _ ->
      decode.failure(
        Stored(
          id:,
          cause: contract.id(cause),
          chain: Chain(Root(source, id.partition, contract.id(cause)), depth),
          message: backend.Call("", ""),
          tx:,
          at:,
        ),
        "an outbox line",
      )
  }
}

/// Lines in the order of their partitions' keys, then of their numbers.
fn by_partition(lines: List(Stored)) -> List(Stored) {
  list.sort(lines, fn(a, b) {
    string.compare(
      contract.partition_text(a.id.partition),
      contract.partition_text(b.id.partition),
    )
    |> order.break_tie(int.compare(a.id.seq, b.id.seq))
  })
}

/// Microseconds since the epoch of a timestamp column, as SQL.
fn micros(column: String) -> String {
  "(extract(epoch FROM " <> column <> ") * 1000000)::bigint"
}

fn query_failed(error: pog.QueryError) -> Failure {
  StoreDown(describe(error))
}

/// Why a transaction outside a turn stopped short, as the store's failure.
fn turn_failure_reason(failure: TurnFailure) -> String {
  case failure {
    LockNotTaken -> "the lock was not taken"
    Unanswered(reason) | TurnCrashed(reason) -> reason
    OutcomeUnknown(shire.CommitUnanswered(reason)) -> reason
    backend.NotOffered -> "the work is no longer offered"
  }
}

/// The states of a schedule (`backend.Schedule`), as its rows store them.
const work_states = "'free', 'paused', 'parked', 'held'"

/// The columns of how a row's work is offered, of the states `states`: the
/// state, when its pause, lease or patience ends, and its holder.
fn schedule_columns(states: String) -> String {
  "schedule text NOT NULL DEFAULT 'free' CHECK (schedule IN (" <> states <> ")),
  ends timestamptz,
  holder text,
  CHECK ((ends IS NOT NULL) = (schedule IN ('paused', 'held'))),
  CHECK ((holder IS NOT NULL) = (schedule = 'held'))"
}

/// Work offered to every copy.
const free_sql = "schedule = 'free', ends = NULL, holder = NULL"

/// `backend.ready`, as SQL over the schedule columns at `now`.
fn ready_sql(now: String) -> String {
  "schedule <> 'parked'
  AND (schedule <> 'paused' OR ends <= " <> now <> ")"
}

/// `backend.offered`, as SQL over the schedule columns prefixed by `p`, at
/// `now`, for the holder `holder` of the claim `claim`.
fn offered_sql(p: String, now: String, holder: String, claim: Claim) -> String {
  p
  <> "schedule <> 'parked' AND CASE "
  <> p
  <> "schedule WHEN 'free' THEN true WHEN 'held' THEN CASE WHEN "
  <> p
  <> "holder = "
  <> holder
  <> " THEN "
  <> p
  <> "ends > "
  <> now
  <> " OR "
  <> p
  <> "ends + "
  <> lease_span(claim)
  <> " <= "
  <> now
  <> " ELSE "
  <> p
  <> "ends <= "
  <> now
  <> " END ELSE "
  <> p
  <> "ends <= "
  <> now
  <> " END"
}

/// `backend.call_offered`, as SQL over a call's columns prefixed by `p`.
fn call_offered_sql(
  p: String,
  now: String,
  holder: String,
  claim: Claim,
) -> String {
  offered_sql(p, now, holder, claim)
  <> " AND ("
  <> p
  <> "begun IS NULL OR "
  <> p
  <> "begun <= "
  <> now
  <> ")"
}

/// `backend.claimed`, as the SQL assignments over the schedule columns
/// prefixed by `p`, for the holder `holder` until `until`, at `now`.
fn claimed_sql(
  p: String,
  holder: String,
  until: String,
  now: String,
) -> String {
  "schedule = 'held', holder = " <> holder <> ",
  ends = CASE WHEN " <> p <> "schedule = 'held' AND " <> p <> "holder = " <> holder <> "
    AND " <> p <> "ends > " <> now <> " THEN " <> p <> "ends ELSE " <> until <> " END"
}

/// `backend.wakes` over the rows of
/// `table` that `only` selects, as SQL arms of a union of instants after
/// `$1` for the holder `$2`: one probe of an index each.
fn wakes_sql(table: String, only: String, claim: Claim) -> String {
  let span = lease_span(claim)
  "(SELECT ends FROM " <> table <> " WHERE " <> only <> "
    schedule = 'paused' AND ends > $1 ORDER BY ends LIMIT 1)
  UNION ALL (SELECT ends FROM " <> table <> " WHERE " <> only <> "
    schedule = 'held' AND holder <> $2 AND ends > $1 ORDER BY ends LIMIT 1)
  UNION ALL (SELECT ends + " <> span <> " FROM " <> table <> " WHERE " <> only <> "
    schedule = 'held' AND holder = $2 AND ends <= $1 AND ends + " <> span <> " > $1
    ORDER BY ends LIMIT 1)"
}

/// A call's state, from its schedule columns from the column `at` on.
fn call_state_decoder(at: Int) -> Decoder(backend.CallState) {
  use state <- decode.field(at, decode.string)
  use ends <- decode.field(at + 1, decode.optional(micros_decoder()))
  use holder <- decode.field(at + 2, decode.optional(decode.string))
  use begun <- decode.field(at + 3, decode.optional(micros_decoder()))
  let schedule = case state, ends, holder {
    "free", None, None -> Ok(backend.Free)
    "paused", Some(until), None -> Ok(backend.Paused(until))
    "parked", None, None -> Ok(backend.Parked)
    "held", Some(lease), Some(holder) -> Ok(backend.Held(holder:, lease:))
    _, _, _ -> Error(Nil)
  }
  case schedule, begun {
    Ok(schedule), None -> decode.success(backend.Pending(schedule))
    Ok(schedule), Some(until) ->
      decode.success(backend.Begun(until:, schedule:))
    Error(Nil), _ ->
      decode.failure(backend.Pending(backend.Free), "a call's state")
  }
}

/// The length of a claim's lease, as an SQL interval literal.
fn lease_span(claim: Claim) -> String {
  let #(seconds, nanoseconds) =
    timestamp.difference(claim.now, claim.until)
    |> duration.to_seconds_and_nanoseconds
  let micros = seconds * 1_000_000 + nanoseconds / 1000
  "interval '" <> int.to_string(micros) <> " microseconds'"
}

/// One row of a survey, a note or a claim: a tag, two texts, two numbers
/// and a time.
type Row {
  Row(tag: String, a: String, b: String, m: Int, n: Int, at: Option(Timestamp))
}

fn row_decoder() -> Decoder(Row) {
  use tag <- decode.field(0, decode.string)
  use a <- decode.field(1, decode.string)
  use b <- decode.field(2, decode.string)
  use m <- decode.field(3, decode.optional(decode.int))
  use n <- decode.field(4, decode.optional(decode.int))
  use at <- decode.field(5, decode.optional(micros_decoder()))
  decode.success(Row(
    tag:,
    a:,
    b:,
    m: option.unwrap(m, 0),
    n: option.unwrap(n, 0),
    at:,
  ))
}

fn candidate_of(row: Row) -> Candidate {
  Candidate(
    source: contract.name(row.a),
    partition: contract.partition(row.b),
    next: row.m,
    upto: row.n,
    since: option.unwrap(row.at, timestamp.from_unix_seconds(0)),
  )
}

fn survey(
  store: Store,
  sources: List(Name),
  at_most: Int,
  claim: Claim,
) -> Result(backend.Survey, Failure) {
  let t = table(store.schema, _)
  pog.query(
    "SELECT 'm', source, partition, tx, seq, NULL::bigint FROM "
    <> t("shire_marks")
    <> " WHERE state_machine = $5 AND source = ANY($1::text[])
UNION ALL
SELECT 'p', c.source, c.partition, c.next, c.upto, "
    <> micros("c.since")
    <> " FROM unnest($1::text[]) AS s(source)
CROSS JOIN LATERAL (
  SELECT p.source, p.partition, p.next, p.upto, p.since FROM "
    <> t("shire_places")
    <> " p
  WHERE p.state_machine = $5 AND p.source = s.source AND p.next <= p.upto
    AND "
    <> offered_sql("p.", "$2", "$3", claim)
    <> "
  ORDER BY p.since, p.partition LIMIT $4) c
UNION ALL
(SELECT 't', partition, signal, generation, NULL::bigint, "
    <> micros("due")
    <> " FROM "
    <> t("shire_timers")
    <> "
  WHERE state_machine = $5 AND status = 'armed' AND due <= $2 AND "
    <> offered_sql("", "$2", "$3", claim)
    <> "
  ORDER BY due, partition, signal LIMIT $4)
UNION ALL
(SELECT 'c', partition, '', seq, NULL::bigint, "
    <> micros("at")
    <> " FROM "
    <> t("shire_calls")
    <> "
  WHERE state_machine = $5 AND "
    <> call_offered_sql("", "$2", "$3", claim)
    <> "
  ORDER BY at, partition, seq LIMIT $4)",
  )
  |> pog.parameter(pog.array(pog.text, list.map(sources, contract.name_text)))
  |> pog.parameter(pog.timestamp(claim.now))
  |> pog.parameter(pog.text(claim.holder))
  |> pog.parameter(pog.int(at_most))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning(row_decoder())
  |> execute(store)
  |> result.map_error(query_failed)
  |> result.map(fn(returned) {
    let rows = returned.rows
    backend.Survey(
      marks: list.filter_map(rows, fn(row) {
        case row.tag {
          "m" -> Ok(#(contract.name(row.a), Mark(row.m, row.b, row.n)))
          _ -> Error(Nil)
        }
      }),
      offers: list.filter_map(rows, fn(row) {
        let since = option.unwrap(row.at, claim.now)
        case row.tag {
          "p" -> Ok(backend.Behind(candidate_of(row)))
          "t" ->
            Ok(backend.Ready(
              Fire(TimerId(
                store.state_machine,
                contract.partition(row.a),
                row.b,
                row.m,
              )),
              since,
            ))
          "c" ->
            Ok(backend.Ready(
              work.Call(LineId(
                store.state_machine,
                contract.partition(row.a),
                row.m,
              )),
              since,
            ))
          _ -> Error(Nil)
        }
      }),
    )
  })
}

fn walk(
  store: Store,
  readings: List(#(Reading, Mark)),
  limit: Int,
) -> Result(List(Walked), Failure) {
  let marks = list.map(readings, fn(one) { one.1 })
  use rows <- result.map(
    pog.query("WITH x AS MATERIALIZED (
  SELECT pg_snapshot_xmin(pg_current_snapshot())::text::bigint AS xmin)
SELECT " <> line_columns <> ", r.i
FROM x, unnest($1::bigint[], $2::text[], $3::bigint[]) WITH ORDINALITY
  AS r(mark_tx, mark_partition, mark_seq, i)
CROSS JOIN LATERAL (
  SELECT o.* FROM " <> table(store.schema, "shire_outbox") <> " o
  WHERE o.state_machine = $5
    AND (o.tx, o.partition, o.seq) > (r.mark_tx, r.mark_partition, r.mark_seq)
    AND o.tx < x.xmin
  ORDER BY o.tx, o.partition, o.seq LIMIT $4) o
ORDER BY r.i, tx, partition, seq")
    |> pog.parameter(pog.array(pog.int, list.map(marks, fn(m) { m.tx })))
    |> pog.parameter(pog.array(pog.text, list.map(marks, fn(m) { m.partition })))
    |> pog.parameter(pog.array(pog.int, list.map(marks, fn(m) { m.seq })))
    |> pog.parameter(pog.int(limit))
    |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
    |> pog.returning({
      use line <- decode.then(line_decoder(store.state_machine))
      use i <- decode.field(16, decode.int)
      decode.success(#(i, line))
    })
    |> execute(store)
    |> result.map_error(query_failed),
  )
  let by_reading = list.group(rows.rows, fn(row) { row.0 })
  list.index_map(readings, fn(one, index) {
    let #(reading, mark) = one
    let walked =
      dict.get(by_reading, index + 1)
      |> result.unwrap([])
      |> list.reverse
      |> list.map(fn(row) { row.1 })
    let mark = case list.last(walked) {
      Ok(line) -> backend.mark_of(line)
      Error(Nil) -> mark
    }
    Walked(
      reading:,
      lines: list.filter(walked, backend.reads(reading, _)),
      mark:,
      more: list.length(walked) >= limit,
    )
  })
}

/// The mark past every line a walk could read now: every transaction
/// older than the snapshot's xmin has ended, and none at or past it is
/// read by a walk now.
fn frontier(store: Store) -> Result(Mark, Failure) {
  pog.query("SELECT pg_snapshot_xmin(pg_current_snapshot())::text::bigint")
  |> pog.returning(decode.field(0, decode.int, decode.success))
  |> execute(store)
  |> result.map_error(query_failed)
  |> result.try(fn(returned) {
    case returned.rows {
      [xmin] -> Ok(Mark(tx: xmin, partition: "", seq: 0))
      _ -> Error(StoreDown("the frontier was not returned"))
    }
  })
}

/// Keep the start of each edge given that has none kept, and give the
/// start kept of every edge: one statement.
fn starts(
  store: Store,
  edges: List(#(Name, String, Mark)),
) -> Result(List(#(Name, String, Mark)), Failure) {
  let t = table(store.schema, "shire_edges")
  pog.query(with_known(store) <> ", added AS (
  INSERT INTO " <> t <> " (state_machine, source, kind, tx, partition, seq)
  SELECT $6, * FROM unnest($1::text[], $2::text[], $3::bigint[], $4::text[],
    $5::bigint[]) WHERE " <> holds <> "
  ON CONFLICT (state_machine, source, kind) DO NOTHING
  RETURNING source, kind, tx, partition, seq)
SELECT source, kind, tx, partition, seq FROM added
UNION
SELECT source, kind, tx, partition, seq FROM " <> t <> "
WHERE state_machine = $6")
  |> pog.parameter(pog.array(
    pog.text,
    list.map(edges, fn(edge) { contract.name_text(edge.0) }),
  ))
  |> pog.parameter(pog.array(pog.text, list.map(edges, fn(edge) { edge.1 })))
  |> pog.parameter(pog.array(
    pog.int,
    list.map(edges, fn(edge) { { edge.2 }.tx }),
  ))
  |> pog.parameter(pog.array(
    pog.text,
    list.map(edges, fn(edge) { { edge.2 }.partition }),
  ))
  |> pog.parameter(pog.array(
    pog.int,
    list.map(edges, fn(edge) { { edge.2 }.seq }),
  ))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning({
    use source <- decode.field(0, decode.string)
    use kind <- decode.field(1, decode.string)
    use tx <- decode.field(2, decode.int)
    use partition <- decode.field(3, decode.string)
    use seq <- decode.field(4, decode.int)
    decode.success(#(contract.name(source), kind, Mark(tx:, partition:, seq:)))
  })
  |> execute(store)
  |> result.map(fn(returned) { returned.rows })
  |> result.map_error(query_failed)
}

fn note(
  store: Store,
  walked: List(Walked),
  claim: Claim,
) -> Result(List(Candidate), Failure) {
  let t = table(store.schema, _)
  let lines =
    list.flat_map(walked, fn(one) {
      list.map(one.lines, fn(line) { #(one.reading.source, line.id, line.at) })
    })
  // A mark is a hint, written only forward, and only by a copy that finds
  // it free: a mark row another copy holds is skipped, and so is a mark
  // another copy is inserting (the advisory lock), so no copy ever waits
  // on a mark. A mark left behind costs a walk again.
  pog.query(with_known(store) <> ", walked AS (
  SELECT * FROM unnest($1::text[], $2::bigint[], $3::text[], $4::bigint[])
    AS w(source, tx, partition, seq)),
free AS MATERIALIZED (
  SELECT m.source FROM " <> t("shire_marks") <> " m JOIN walked w USING (source)
  WHERE m.state_machine = $11
    AND (w.tx, w.partition, w.seq) > (m.tx, m.partition, m.seq)
  FOR UPDATE OF m SKIP LOCKED),
moved AS (
  UPDATE " <> t("shire_marks") <> " m
  SET tx = w.tx, partition = w.partition, seq = w.seq
  FROM walked w JOIN free f USING (source)
  WHERE m.state_machine = $11 AND m.source = w.source
    AND (w.tx, w.partition, w.seq) > (m.tx, m.partition, m.seq)),
added AS (
  INSERT INTO " <> t("shire_marks") <> " (state_machine, source, tx, partition, seq)
  SELECT $11, w.source, w.tx, w.partition, w.seq FROM walked w
  WHERE NOT EXISTS (
      SELECT 1 FROM " <> t("shire_marks") <> " m
      WHERE m.state_machine = $11 AND m.source = w.source)
    AND pg_try_advisory_xact_lock(hashtext('" <> t("shire_marks") <> "'),
      hashtext(length($11) || ':' || $11 || w.source))
  ON CONFLICT (state_machine, source) DO NOTHING),
lines AS (
  SELECT source, partition, max(seq) AS upto, min(at) AS since
  FROM unnest($5::text[], $6::text[], $7::bigint[], $8::timestamptz[])
    AS l(source, partition, seq, at)
  GROUP BY source, partition),
noted AS (
  INSERT INTO " <> t("shire_places") <> " AS p
    (state_machine, source, partition, next, upto, since)
  SELECT $11, source, partition, 1, upto, since FROM lines WHERE " <> holds <> "
  ON CONFLICT (state_machine, source, partition) DO UPDATE
  SET upto = greatest(p.upto, excluded.upto),
    since = CASE WHEN p.next > p.upto THEN excluded.since ELSE p.since END
  RETURNING p.*)
SELECT 'p', source, partition, next, upto, " <> micros("since") <> " FROM noted
WHERE next <= upto AND " <> offered_sql("", "$9", "$10", claim) <> "
ORDER BY since, partition")
  |> pog.parameter(pog.array(
    pog.text,
    list.map(walked, fn(w) { contract.name_text(w.reading.source) }),
  ))
  |> pog.parameter(pog.array(pog.int, list.map(walked, fn(w) { w.mark.tx })))
  |> pog.parameter(pog.array(
    pog.text,
    list.map(walked, fn(w) { w.mark.partition }),
  ))
  |> pog.parameter(pog.array(pog.int, list.map(walked, fn(w) { w.mark.seq })))
  |> pog.parameter(pog.array(
    pog.text,
    list.map(lines, fn(l) { contract.name_text(l.0) }),
  ))
  |> pog.parameter(pog.array(
    pog.text,
    list.map(lines, fn(l) { contract.partition_text({ l.1 }.partition) }),
  ))
  |> pog.parameter(pog.array(pog.int, list.map(lines, fn(l) { { l.1 }.seq })))
  |> pog.parameter(pog.array(pog.timestamp, list.map(lines, fn(l) { l.2 })))
  |> pog.parameter(pog.timestamp(claim.now))
  |> pog.parameter(pog.text(claim.holder))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning(row_decoder())
  |> execute(store)
  |> result.map(fn(returned) { list.map(returned.rows, candidate_of) })
  |> result.map_error(query_failed)
}

fn heads(
  store: Store,
  places: List(#(Reading, Candidate)),
) -> Result(List(#(Name, LineId)), Failure) {
  let readings = list.map(places, fn(one) { one.0 })
  let kinds =
    list.index_map(readings, fn(reading, index) {
      list.map(reading.kinds, fn(kind) { #(index + 1, kind.0, kind.1) })
    })
    |> list.flatten
  pog.query("SELECT r.i, h.seq
FROM unnest($1::text[], $2::bigint[], $3::bigint[], $4::text[])
  WITH ORDINALITY AS r(partition, next, upto, reader, i)
CROSS JOIN LATERAL (
  SELECT o.seq FROM " <> table(store.schema, "shire_outbox") <> " o
  WHERE o.state_machine = $10 AND o.partition = r.partition
    AND o.seq >= r.next AND o.seq <= r.upto
    AND ((o.kind = 'fact' AND EXISTS (
          SELECT 1 FROM unnest($5::bigint[], $6::text[], $7::bigint[],
              $8::text[], $9::bigint[])
            AS k(i, topic, tx, partition, seq)
          WHERE k.i = r.i AND k.topic = o.topic
            AND (o.tx, o.partition, o.seq) > (k.tx, k.partition, k.seq)))
      OR (o.kind IN ('tell', 'ask', 'answer') AND o.addressee = r.reader))
  ORDER BY o.seq LIMIT 1) h")
  |> pog.parameter(pog.array(
    pog.text,
    list.map(places, fn(one) { contract.partition_text({ one.1 }.partition) }),
  ))
  |> pog.parameter(pog.array(
    pog.int,
    list.map(places, fn(one) { { one.1 }.next }),
  ))
  |> pog.parameter(pog.array(
    pog.int,
    list.map(places, fn(one) { { one.1 }.upto }),
  ))
  |> pog.parameter(pog.array(
    pog.text,
    list.map(readings, fn(r) { contract.name_text(r.reader) }),
  ))
  |> pog.parameter(pog.array(pog.int, list.map(kinds, fn(k) { k.0 })))
  |> pog.parameter(pog.array(pog.text, list.map(kinds, fn(k) { k.1 })))
  |> pog.parameter(pog.array(pog.int, list.map(kinds, fn(k) { { k.2 }.tx })))
  |> pog.parameter(pog.array(
    pog.text,
    list.map(kinds, fn(k) { { k.2 }.partition }),
  ))
  |> pog.parameter(pog.array(pog.int, list.map(kinds, fn(k) { { k.2 }.seq })))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning({
    use i <- decode.field(0, decode.int)
    use seq <- decode.field(1, decode.int)
    decode.success(#(i, seq))
  })
  |> execute(store)
  |> result.map_error(query_failed)
  |> result.map(fn(returned) {
    list.filter_map(returned.rows, fn(row) {
      list.drop(places, row.0 - 1)
      |> list.first
      |> result.map(fn(one) {
        let #(reading, place) = one
        #(
          reading.reader,
          LineId(
            of: store.state_machine,
            partition: place.partition,
            seq: row.1,
          ),
        )
      })
    })
  })
}

fn claim_work(
  store: Store,
  works: List(Work),
  claim: Claim,
) -> Result(List(Work), Failure) {
  let places =
    list.filter_map(works, fn(work) {
      case work {
        Deliver(reader, line) if reader == store.state_machine -> Ok(line)
        _ -> Error(Nil)
      }
    })
  let timers =
    list.filter_map(works, fn(work) {
      case work {
        Fire(timer) if timer.of == store.state_machine -> Ok(timer)
        _ -> Error(Nil)
      }
    })
  let calls =
    list.filter_map(works, fn(work) {
      case work {
        work.Call(call) if call.of == store.state_machine -> Ok(call)
        _ -> Error(Nil)
      }
    })
  let t = table(store.schema, _)
  pog.query(with_known(store) <> ", pl AS (
  UPDATE " <> t("shire_places") <> " p SET " <> claimed_sql(
    "p.",
    "$1",
    "$2",
    "$3",
  ) <> ",
    head = v.head
  FROM unnest($4::text[], $5::text[], $6::bigint[])
    AS v(source, partition, head)
  WHERE " <> holds <> " AND p.state_machine = $12 AND p.source = v.source
    AND p.partition = v.partition AND v.head >= p.next AND p.next <= p.upto AND " <> offered_sql(
    "p.",
    "$3",
    "$1",
    claim,
  ) <> "
  RETURNING 'p'::text, p.source, p.partition, v.head, 0::bigint),
tm AS (
  UPDATE " <> t("shire_timers") <> " t SET " <> claimed_sql(
    "t.",
    "$1",
    "$2",
    "$3",
  ) <> "
  FROM unnest($7::text[], $8::text[], $9::bigint[])
    AS v(partition, signal, generation)
  WHERE t.state_machine = $12 AND t.partition = v.partition
    AND t.signal = v.signal
    AND t.generation = v.generation AND t.status = 'armed' AND " <> offered_sql(
    "t.",
    "$3",
    "$1",
    claim,
  ) <> "
  RETURNING 't'::text, t.partition, t.signal, t.generation, 0::bigint),
ca AS (
  UPDATE " <> t("shire_calls") <> " c SET " <> claimed_sql(
    "c.",
    "$1",
    "$2",
    "$3",
  ) <> "
  FROM unnest($10::text[], $11::bigint[]) AS v(partition, seq)
  WHERE c.state_machine = $12 AND c.partition = v.partition AND c.seq = v.seq
    AND " <> call_offered_sql("c.", "$3", "$1", claim) <> "
  RETURNING 'c'::text, c.partition, ''::text, c.seq, 0::bigint)
SELECT *, NULL::bigint FROM pl UNION ALL SELECT *, NULL::bigint FROM tm
UNION ALL SELECT *, NULL::bigint FROM ca")
  |> pog.parameter(pog.text(claim.holder))
  |> pog.parameter(pog.timestamp(claim.until))
  |> pog.parameter(pog.timestamp(claim.now))
  |> pog.parameter(pog.array(
    pog.text,
    list.map(places, fn(line) { contract.name_text(line.of) }),
  ))
  |> pog.parameter(pog.array(
    pog.text,
    list.map(places, fn(line) { contract.partition_text(line.partition) }),
  ))
  |> pog.parameter(pog.array(pog.int, list.map(places, fn(line) { line.seq })))
  |> pog.parameter(pog.array(
    pog.text,
    list.map(timers, fn(timer) { contract.partition_text(timer.partition) }),
  ))
  |> pog.parameter(pog.array(
    pog.text,
    list.map(timers, fn(timer) { timer.signal }),
  ))
  |> pog.parameter(pog.array(
    pog.int,
    list.map(timers, fn(timer) { timer.generation }),
  ))
  |> pog.parameter(pog.array(
    pog.text,
    list.map(calls, fn(call) { contract.partition_text(call.partition) }),
  ))
  |> pog.parameter(pog.array(pog.int, list.map(calls, fn(call) { call.seq })))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning(row_decoder())
  |> execute(store)
  |> result.map_error(query_failed)
  |> result.map(fn(returned) {
    let claimed =
      list.filter_map(returned.rows, fn(row) {
        case row.tag {
          "p" ->
            Ok(Deliver(
              store.state_machine,
              LineId(
                of: contract.name(row.a),
                partition: contract.partition(row.b),
                seq: row.m,
              ),
            ))
          "t" ->
            Ok(
              Fire(TimerId(
                store.state_machine,
                contract.partition(row.a),
                row.b,
                row.m,
              )),
            )
          "c" ->
            Ok(
              work.Call(LineId(
                store.state_machine,
                contract.partition(row.a),
                row.m,
              )),
            )
          _ -> Error(Nil)
        }
      })
      |> set.from_list
    list.filter(works, set.contains(claimed, _))
  })
}

/// The statement `sql` with `statement` run before it, as the common table
/// expression `name`.
fn with(name: String, statement: String, sql: String) -> String {
  case string.starts_with(sql, "WITH ") {
    True ->
      "WITH "
      <> name
      <> " AS ("
      <> statement
      <> "), "
      <> string.drop_start(sql, 5)
    False -> "WITH " <> name <> " AS (" <> statement <> ") " <> sql
  }
}

/// The work a commit passes, by the guard it was entered with: a delivery,
/// a firing (whose commit spends its instance), or a call's result stored.
fn passes(state_machine: Name, guard: backend.Guard) -> Option(Work) {
  case guard {
    backend.Delivering(line:, ..) -> Some(Deliver(state_machine, line))
    backend.Firing(timer:, ..) -> Some(Fire(timer))
    backend.Storing(call) -> Some(work.Call(call))
    backend.Hearing(..) | backend.Unguarded -> None
  }
}

/// The statement that deletes the open track of the work whose key is the
/// value `$at`, of the state machine `machine`, in `tracks`: work that
/// passed is never tried again, so nothing reads it. A track a person
/// parked or skipped stays.
fn forget_sql(tracks: String, machine: String, at: Int) -> String {
  "DELETE FROM "
  <> tracks
  <> " WHERE state_machine = "
  <> machine
  <> " AND work = $"
  <> int.to_string(at)
  <> " AND status = 'open'"
}

/// `statement`, deleting first the open track of `work`, which it passes.
/// The tables are named as `query_in` reads them.
fn forgetting(
  statement: #(String, List(pog.Value)),
  work: Work,
) -> #(String, List(pog.Value)) {
  let #(sql, values) = statement
  #(
    "WITH forgotten AS ("
      <> forget_sql("{tracks}", "{machine}", list.length(values) + 1)
      <> ") "
      <> sql,
    list.append(values, [pog.text(work_key(work))]),
  )
}

/// Move a reader's place past `line`, its head, as a delivery's commit
/// does: never back. The table is named `{places}`, and its state machine
/// `{machine}`.
fn pass_place(line: LineId) -> #(String, List(pog.Value)) {
  #("UPDATE {places} SET next = $3 + 1, head = NULL, " <> free_sql <> "
WHERE state_machine = {machine} AND source = $1 AND partition = $2
  AND next <= $3", [
    pog.text(contract.name_text(line.of)),
    pog.text(contract.partition_text(line.partition)),
    pog.int(line.seq),
  ])
}

/// Move the place past the line, if it is the head recorded there, and
/// then delete the open track of its delivery, which passed.
fn advance(store: Store, line: LineId) -> Result(Bool, Failure) {
  pog.query(
    with_known(store)
    <> ", moved AS (UPDATE "
    <> table(store.schema, "shire_places")
    <> " SET next = $3 + 1, head = NULL, "
    <> free_sql
    <> " WHERE "
    <> holds
    <> " AND state_machine = $4 AND source = $1 AND partition = $2 AND head = $3 RETURNING 1),
forgotten AS ("
    <> forget_sql(table(store.schema, "shire_tracks"), "$4", 5)
    <> " AND EXISTS (SELECT 1 FROM moved))
SELECT count(*) FROM moved",
  )
  |> pog.parameter(pog.text(contract.name_text(line.of)))
  |> pog.parameter(pog.text(contract.partition_text(line.partition)))
  |> pog.parameter(pog.int(line.seq))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.parameter(pog.text(work_key(Deliver(store.state_machine, line))))
  |> pog.returning(decode.field(0, decode.int, decode.success))
  |> execute(store)
  |> result.map(fn(returned) { returned.rows == [1] })
  |> result.map_error(query_failed)
}

/// Whether a line is offered at its reader's place, or, of a call of the
/// store's own, at its row.
fn offered(store: Store, line: LineId, at: Timestamp) -> Result(Bool, Failure) {
  pog.query(
    "SELECT 1 FROM "
    <> table(store.schema, "shire_places")
    <> " WHERE state_machine = $5 AND source = $1 AND partition = $2 AND head = $3 AND "
    <> ready_sql("$4")
    <> "
UNION ALL
SELECT 1 FROM "
    <> table(store.schema, "shire_calls")
    <> " WHERE state_machine = $5 AND $1 = $5 AND partition = $2 AND seq = $3 AND "
    <> ready_sql("$4"),
  )
  |> pog.parameter(pog.text(contract.name_text(line.of)))
  |> pog.parameter(pog.text(contract.partition_text(line.partition)))
  |> pog.parameter(pog.int(line.seq))
  |> pog.parameter(pog.timestamp(at))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> execute(store)
  |> result.map(fn(returned) { returned.count >= 1 })
  |> result.map_error(query_failed)
}

/// Begin a call, in one statement: a call not begun is begun until
/// `claim.until`; a call begun whose patience lapsed is found so. Under a row lock, so that two copies
/// never both begin one call: the second re-reads the row the first wrote.
fn begin_call(
  store: Store,
  line: LineId,
  claim: Claim,
) -> Result(backend.Beginning, Failure) {
  pog.query(
    with_known(store)
    <> " UPDATE "
    <> table(store.schema, "shire_calls")
    <> " p SET begun = COALESCE(p.begun, $5),
  schedule = CASE WHEN p.begun IS NULL THEN 'free' ELSE p.schedule END,
  holder = CASE WHEN p.begun IS NULL THEN NULL ELSE p.holder END,
  ends = CASE WHEN p.begun IS NULL THEN NULL ELSE p.ends END
WHERE "
    <> holds
    <> " AND p.state_machine = $7 AND $1 = $7 AND p.partition = $2 AND p.seq = $3
  AND "
    <> call_offered_sql("p.", "$6", "$4", claim)
    <> " RETURNING p.begun = $5",
  )
  |> pog.parameter(pog.text(contract.name_text(line.of)))
  |> pog.parameter(pog.text(contract.partition_text(line.partition)))
  |> pog.parameter(pog.int(line.seq))
  |> pog.parameter(pog.text(claim.holder))
  |> pog.parameter(pog.timestamp(claim.until))
  |> pog.parameter(pog.timestamp(claim.now))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning(decode.field(0, decode.bool, decode.success))
  |> execute(store)
  |> result.map(fn(returned) {
    case returned.rows {
      [True] -> backend.Began
      [False] -> backend.Lapsed
      _ -> backend.NotBegun
    }
  })
  |> result.map_error(query_failed)
}

/// Let go of the holder's claims on its places, its timers, and its calls,
/// in one statement.
fn release(store: Store, holder: String) -> Result(Nil, Failure) {
  let t = table(store.schema, _)
  pog.query(with_known(store) <> ", pl AS (
  UPDATE " <> t("shire_places") <> " SET " <> free_sql <> "
  WHERE " <> holds <> " AND state_machine = $2 AND holder = $1 RETURNING 1),
tm AS (
  UPDATE " <> t("shire_timers") <> " SET " <> free_sql <> "
  WHERE state_machine = $2 AND holder = $1 RETURNING 1),
ca AS (
  UPDATE " <> t("shire_calls") <> " SET " <> free_sql <> "
  WHERE state_machine = $2 AND holder = $1 RETURNING 1)
SELECT (SELECT count(*) FROM pl) + (SELECT count(*) FROM tm)
  + (SELECT count(*) FROM ca)")
  |> pog.parameter(pog.text(holder))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> execute(store)
  |> result.replace(Nil)
  |> result.map_error(query_failed)
}

fn places(
  store: Store,
  source: Name,
) -> Result(List(#(Partition, Int)), Failure) {
  pog.query(
    "SELECT partition, next FROM "
    <> table(store.schema, "shire_places")
    <> " WHERE state_machine = $2 AND source = $1 ORDER BY partition",
  )
  |> pog.parameter(pog.text(contract.name_text(source)))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning({
    use partition <- decode.field(0, decode.string)
    use next <- decode.field(1, decode.int)
    decode.success(#(contract.partition(partition), next))
  })
  |> execute(store)
  |> result.map(fn(returned) { returned.rows })
  |> result.map_error(query_failed)
}

/// The tables whose rows `watched` counts for a state machine, by their
/// names after `shire_`.
const sized = [
  "partitions", "records", "outbox", "timers", "places", "calls", "owed",
  "marks", "edges", "tracks", "documents",
]

/// How many of a state machine's rows of a table `watched` counts: up to
/// this many exactly, by a walk of the table's key; more, as estimated.
const counted_up_to = 1000

/// One row of `watched` for the table `shire_{name}` of the state machine
/// `$1` in the schema `$2`: `'s'`, the name, and its rows. At most
/// `counted_up_to` are counted, through the key's index; past that, the
/// table's live rows by the statistics collector times the state machine's
/// share of the table in the last `ANALYZE`'s sample (the whole table
/// before one), and never fewer than were counted.
fn size_sql(schema: Schema, name: String) -> String {
  let relation = "shire_" <> name
  let cap = int.to_string(counted_up_to)
  "SELECT 's', '" <> name <> "', '', CASE WHEN c.n > " <> cap <> " THEN
  greatest(c.n, (SELECT round(greatest(st.n_live_tup, 0) * coalesce((
    SELECT f.freq FROM pg_stats ps CROSS JOIN LATERAL
      unnest(ps.most_common_vals::text::text[], ps.most_common_freqs)
      AS f(v, freq)
    WHERE ps.schemaname = $2 AND ps.tablename = '" <> relation <> "'
      AND ps.attname = 'state_machine' AND f.v = $1), 1))::bigint
  FROM pg_stat_user_tables st
  WHERE st.schemaname = $2 AND st.relname = '" <> relation <> "'))
  ELSE c.n END, NULL::bigint, NULL::bigint
FROM (SELECT count(*) AS n FROM (SELECT 1 FROM " <> table(schema, relation) <> "
  WHERE state_machine = $1 LIMIT " <> int.to_string(counted_up_to + 1) <> ") AS l) AS c
"
}

/// The backlog of a reader's store, from the partial indexes of places
/// behind, parked and waiting, and of timers waiting and parked; the size
/// of each of its tables (`size_sql`); and the lines of its state machine
/// committed that no walk reads yet, at or past the snapshot's xmin (see
/// `walk`), by the commit-order index: up to `counted_up_to` counted, one
/// more past that, and the turn of the oldest.
fn watched(store: Store) -> Result(backend.Watched, Failure) {
  let t = table(store.schema, _)
  pog.query(
    "SELECT 'b', source, '', sum(upto - next + 1)::bigint, NULL::bigint, "
    <> micros("min(since)")
    <> " FROM "
    <> t("shire_places")
    <> " WHERE state_machine = $1 AND next <= upto AND schedule <> 'parked'
GROUP BY source
UNION ALL
SELECT 'b', source, '', sum(upto - next + 1)::bigint, NULL::bigint, "
    <> micros("min(since)")
    <> " FROM "
    <> t("shire_places")
    <> " WHERE state_machine = $1 AND schedule = 'parked' GROUP BY source
UNION ALL
SELECT 'b', $1, '', count(*), NULL::bigint, "
    <> micros("min(at)")
    <> " FROM "
    <> t("shire_calls")
    <> " WHERE state_machine = $1 HAVING count(*) > 0
UNION ALL
SELECT 'm', source, partition, tx, seq, NULL::bigint FROM "
    <> t("shire_marks")
    <> " WHERE state_machine = $1
UNION ALL
SELECT 'r', '', '', (SELECT count(*) FROM "
    <> t("shire_places")
    <> " WHERE state_machine = $1 AND schedule = 'paused') + (SELECT count(*) FROM "
    <> t("shire_timers")
    <> " WHERE state_machine = $1 AND schedule = 'paused') + (SELECT count(*) FROM "
    <> t("shire_calls")
    <> " WHERE state_machine = $1 AND schedule = 'paused'), NULL::bigint, NULL::bigint
UNION ALL
SELECT 'k', '', '', (SELECT count(*) FROM "
    <> t("shire_places")
    <> " WHERE state_machine = $1 AND schedule = 'parked') + (SELECT count(*) FROM "
    <> t("shire_timers")
    <> " WHERE state_machine = $1 AND schedule = 'parked') + (SELECT count(*) FROM "
    <> t("shire_calls")
    <> " WHERE state_machine = $1 AND schedule = 'parked'), NULL::bigint, NULL::bigint
UNION ALL
SELECT 'h', '', '', count(*), NULL::bigint, "
    <> micros("min(h.at)")
    <> " FROM (SELECT o.at FROM "
    <> t("shire_outbox")
    <> " o WHERE o.state_machine = $1
  AND o.tx >= (SELECT pg_snapshot_xmin(pg_current_snapshot())::text::bigint)
  ORDER BY o.tx LIMIT "
    <> int.to_string(counted_up_to + 1)
    <> ") AS h
"
    <> string.concat(
      list.map(sized, fn(name) { "UNION ALL " <> size_sql(store.schema, name) }),
    ),
  )
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.parameter(pog.text(store.schema.name))
  |> pog.returning(row_decoder())
  |> execute(store)
  |> result.map_error(query_failed)
  |> result.map(fn(returned) {
    let rows = returned.rows
    let count = fn(tag) {
      list.find(rows, fn(row: Row) { row.tag == tag })
      |> result.map(fn(row) { row.m })
      |> result.unwrap(0)
    }
    backend.Watched(
      behind: list.filter(rows, fn(row) { row.tag == "b" })
        |> list.group(fn(row) { row.a })
        |> dict.to_list
        |> list.map(fn(group) {
          #(
            contract.name(group.0),
            list.fold(group.1, 0, fn(sum, row) { sum + row.m }),
            list.filter_map(group.1, fn(row) { option.to_result(row.at, Nil) })
              |> list.sort(timestamp.compare)
              |> list.first
              |> option.from_result,
          )
        }),
      marks: list.filter_map(rows, fn(row) {
        case row.tag {
          "m" -> Ok(#(contract.name(row.a), Mark(row.m, row.b, row.n)))
          _ -> Error(Nil)
        }
      }),
      retrying: count("r"),
      parked: count("k"),
      sizes: list.filter_map(rows, fn(row) {
        case row.tag {
          "s" -> Ok(#(row.a, row.m))
          _ -> Error(Nil)
        }
      }),
      held_back: list.find_map(rows, fn(row) {
        case row.tag, row.m, row.at {
          "h", lines, Some(at) if lines > 0 -> Ok(#(lines, at))
          _, _, _ -> Error(Nil)
        }
      })
        |> option.from_result,
    )
  })
}

/// When the first committed line past each mark was committed: one probe
/// of the commit-order index per mark.
fn first_after(
  store: Store,
  marks: List(Mark),
) -> Result(List(Option(Timestamp)), Failure) {
  pog.query("WITH x AS MATERIALIZED (
  SELECT pg_snapshot_xmin(pg_current_snapshot())::text::bigint AS xmin)
SELECT r.i, " <> micros("o.at") <> "
FROM x, unnest($1::bigint[], $2::text[], $3::bigint[]) WITH ORDINALITY
  AS r(tx, partition, seq, i)
CROSS JOIN LATERAL (
  SELECT o.at FROM " <> table(store.schema, "shire_outbox") <> " o
  WHERE o.state_machine = $4
    AND (o.tx, o.partition, o.seq) > (r.tx, r.partition, r.seq)
    AND o.tx < x.xmin
  ORDER BY o.tx, o.partition, o.seq LIMIT 1) o")
  |> pog.parameter(pog.array(pog.int, list.map(marks, fn(m) { m.tx })))
  |> pog.parameter(pog.array(pog.text, list.map(marks, fn(m) { m.partition })))
  |> pog.parameter(pog.array(pog.int, list.map(marks, fn(m) { m.seq })))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning({
    use i <- decode.field(0, decode.int)
    use at <- decode.field(1, micros_decoder())
    decode.success(#(i, at))
  })
  |> execute(store)
  |> result.map_error(query_failed)
  |> result.map(fn(returned) {
    let found = dict.from_list(returned.rows)
    list.index_map(marks, fn(_, index) {
      dict.get(found, index + 1) |> option.from_result
    })
  })
}

fn next_wake(
  stores: List(Store),
  claim: Claim,
) -> Result(Option(Timestamp), Failure) {
  list.try_map(stores, fn(store) {
    let t = table(store.schema, _)
    pog.query("SELECT " <> micros("min(w)") <> " FROM (
  (SELECT due FROM " <> t("shire_timers") <> " WHERE state_machine = $3
    AND status = 'armed' AND schedule <> 'parked' AND due > $1
    ORDER BY due LIMIT 1)
  UNION ALL " <> wakes_sql(
      t("shire_timers"),
      "state_machine = $3 AND status = 'armed' AND",
      claim,
    ) <> "
  UNION ALL " <> wakes_sql(t("shire_places"), "state_machine = $3 AND", claim) <> "
  UNION ALL " <> wakes_sql(t("shire_calls"), "state_machine = $3 AND", claim) <> "
  UNION ALL (SELECT begun FROM " <> t("shire_calls") <> "
    WHERE state_machine = $3 AND begun > $1 ORDER BY begun LIMIT 1)
) AS w(w)")
    |> pog.parameter(pog.timestamp(claim.now))
    |> pog.parameter(pog.text(claim.holder))
    |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
    |> pog.returning(decode.field(
      0,
      decode.optional(micros_decoder()),
      decode.success,
    ))
    |> execute(store)
    |> result.map(fn(returned) {
      list.first(returned.rows) |> result.unwrap(None)
    })
    |> result.map_error(query_failed)
  })
  |> result.map(fn(found) {
    option.values(found)
    |> list.sort(timestamp.compare)
    |> list.first
    |> option.from_result
  })
}

/// Spend the instance `generation` of the timer of `command` if it is
/// still the armed one.
fn spend_timer(
  partition: Partition,
  signal: String,
  generation: Int,
) -> #(String, List(pog.Value)) {
  #("UPDATE {timers} SET status = 'fired', " <> free_sql <> "
WHERE state_machine = {machine} AND partition = $1 AND signal = $2
  AND generation = $3 AND status = 'armed'", [
    pog.text(contract.partition_text(partition)),
    pog.text(signal),
    pog.int(generation),
  ])
}

/// A statement with its tables filled in for `store`'s schema, `known`
/// (`{known}`, `{holds}`), and its state machine, `{machine}`, as its last
/// value.
fn query_in(
  statement: #(String, List(pog.Value)),
  store: Store,
) -> pog.Query(Nil) {
  let schema = store.schema
  let machine = "$" <> int.to_string(list.length(statement.1) + 1)
  let sql =
    statement.0
    |> string.replace("{known}", with_known(store))
    |> string.replace("{holds}", holds)
    |> string.replace("{places}", table(schema, "shire_places"))
    |> string.replace("{timers}", table(schema, "shire_timers"))
    |> string.replace("{calls}", table(schema, "shire_calls"))
    |> string.replace("{tracks}", table(schema, "shire_tracks"))
    |> string.replace("{machine}", machine)
  let values = case string.contains(statement.0, "{machine}") {
    True ->
      list.append(statement.1, [
        pog.text(contract.name_text(store.state_machine)),
      ])
    False -> statement.1
  }
  list.fold(values, pog.query(sql), pog.parameter)
}

fn line(store: Store, id: LineId) -> Result(Option(Stored), Failure) {
  pog.query(
    "SELECT "
    <> line_columns
    <> " FROM "
    <> table(store.schema, "shire_outbox")
    <> " WHERE state_machine = $3 AND partition = $1 AND seq = $2",
  )
  |> pog.parameter(pog.text(contract.partition_text(id.partition)))
  |> pog.parameter(pog.int(id.seq))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning(line_decoder(id.of))
  |> execute(store)
  |> result.map(fn(returned) { list.first(returned.rows) |> option.from_result })
  |> result.map_error(query_failed)
}

fn unread(store: Store, readers: List(Name)) -> Result(List(Stored), Failure) {
  pog.query(
    "SELECT "
    <> line_columns
    <> " FROM "
    <> table(store.schema, "shire_outbox")
    <> " WHERE state_machine = $2 AND kind IN ('tell', 'ask', 'answer')
  AND NOT (addressee = ANY($1::text[]))",
  )
  |> pog.parameter(pog.array(pog.text, list.map(readers, contract.name_text)))
  |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
  |> pog.returning(line_decoder(store.state_machine))
  |> execute(store)
  |> result.map(fn(returned) { by_partition(returned.rows) })
  |> result.map_error(query_failed)
}

// Contents.

/// Every partition of the store's state machine that a committed turn wrote, or
/// only `only`: its lines in order and its timer rows by signal, all read
/// in one read-only transaction, so lines and timers are of one moment.
fn contents(
  store: Store,
  only: Option(Partition),
) -> Result(List(backend.Contents), Failure) {
  let only = pog.nullable(pog.text, option.map(only, contract.partition_text))
  let machine = pog.text(contract.name_text(store.state_machine))
  let read =
    transacted(store, fn(conn) {
      // A read is always safe to make again: a connection found closed at
      // any of its statements is tried once more.
      let run = fn(query) {
        pog.execute(query, conn)
        |> result.map(fn(returned: pog.Returned(a)) { returned.rows })
        |> result.map_error(fn(error) {
          case error {
            pog.QueryTimeout -> Closed
            error -> Failed(Unanswered(describe(error)))
          }
        })
      }
      use _ <- result.try(
        run(pog.query(
          "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY",
        )),
      )
      use partitions <- result.try(run(
        pog.query(
          "SELECT partition FROM "
          <> table(store.schema, "shire_partitions")
          <> " WHERE state_machine = $2 AND ($1::text IS NULL OR partition = $1)",
        )
        |> pog.parameter(only)
        |> pog.parameter(machine)
        |> pog.returning(decode.field(0, decode.string, decode.success)),
      ))
      use lines <- result.try(run(
        pog.query(
          "SELECT "
          <> line_columns
          <> " FROM "
          <> table(store.schema, "shire_outbox")
          <> " WHERE state_machine = $2 AND ($1::text IS NULL OR partition = $1)",
        )
        |> pog.parameter(only)
        |> pog.parameter(machine)
        |> pog.returning(line_decoder(store.state_machine)),
      ))
      use calls <- result.try(run(
        pog.query(
          "SELECT partition, seq, schedule, "
          <> micros("ends")
          <> ", holder, "
          <> micros("begun")
          <> " FROM "
          <> table(store.schema, "shire_calls")
          <> " WHERE state_machine = $2 AND ($1::text IS NULL OR partition = $1)",
        )
        |> pog.parameter(only)
        |> pog.parameter(machine)
        |> pog.returning({
          use partition <- decode.field(0, decode.string)
          use seq <- decode.field(1, decode.int)
          use state <- decode.then(call_state_decoder(2))
          decode.success(#(partition, backend.CallRow(seq:, state:)))
        }),
      ))
      use timers <- result.map(run(
        pog.query(
          "SELECT "
          <> timer_columns
          <> ", partition FROM "
          <> table(store.schema, "shire_timers")
          <> " WHERE state_machine = $2 AND ($1::text IS NULL OR partition = $1)",
        )
        |> pog.parameter(only)
        |> pog.parameter(machine)
        |> pog.returning({
          use timer <- decode.then(timer_decoder())
          use partition <- decode.field(6, decode.string)
          decode.success(#(partition, timer))
        }),
      ))
      #(partitions, lines, timers, calls)
    })
  case read {
    Ok(Error(pog.TransactionRolledBack(Failed(failure)))) ->
      Error(StoreDown(turn_failure_reason(failure)))
    Ok(Error(pog.TransactionRolledBack(_))) ->
      Error(StoreDown(describe(pog.QueryTimeout)))
    Ok(Error(pog.TransactionQueryError(error))) ->
      Error(StoreDown(describe(error)))
    Error(reason) -> Error(StoreDown(reason))
    Ok(Ok(#(partitions, lines, timers, calls))) -> {
      // Grouped once, so the read grows with the lines and timers, not
      // with them times the partitions.
      let lines =
        list.group(by_partition(lines), fn(line) {
          contract.partition_text(line.id.partition)
        })
      let timers = list.group(timers, fn(one) { one.0 })
      let calls = list.group(calls, fn(one) { one.0 })
      Ok(
        list.sort(partitions, string.compare)
        |> list.map(fn(partition) {
          backend.Contents(
            partition: contract.partition(partition),
            lines: dict.get(lines, partition)
              |> result.unwrap([])
              |> list.reverse,
            timers: dict.get(timers, partition)
              |> result.unwrap([])
              |> list.map(fn(one) { one.1 })
              |> list.sort(fn(a, b) { string.compare(a.signal, b.signal) }),
            calls: dict.get(calls, partition)
              |> result.unwrap([])
              |> list.map(fn(one) { one.1 })
              |> list.sort(fn(a, b) { int.compare(a.seq, b.seq) }),
          )
        }),
      )
    }
  }
}

// Tracks.

const track_columns =
  "work, tries, counted, (extract(epoch FROM retry_at) * 1000000)::bigint, last, status, detail"

fn track_decoder() -> Decoder(Result(#(Work, Track), Nil)) {
  use work <- decode.field(0, decode.string)
  use tries <- decode.field(1, decode.int)
  use counted <- decode.field(2, decode.int)
  use retry_at <- decode.field(3, decode.optional(micros_decoder()))
  use last <- decode.field(4, decode.optional(decode.string))
  use status <- decode.field(5, decode.string)
  use detail <- decode.field(6, decode.string)
  decode.success({
    use work <- result.try(work_from_key(work))
    use last <- result.try(case last {
      None -> Ok(None)
      Some(last) -> why_from_text(last) |> result.map(Some)
    })
    use status <- result.map(status_from(status, detail))
    #(work, Track(tries:, counted:, retry_at:, last:, status:))
  })
}

/// The tracks of `works` kept in `store`'s schema.
fn tracks_of(
  store: Store,
  works: List(Work),
) -> Result(Dict(Work, Track), Failure) {
  case works {
    [] -> Ok(dict.new())
    _ ->
      pog.query(
        "SELECT "
        <> track_columns
        <> " FROM "
        <> table(store.schema, "shire_tracks")
        <> " WHERE state_machine = $2 AND work = ANY($1::text[])",
      )
      |> pog.parameter(pog.array(pog.text, list.map(works, work_key)))
      |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
      |> pog.returning(track_decoder())
      |> execute(store)
      |> result.map_error(query_failed)
      |> result.try(fn(returned) {
        list.try_map(returned.rows, fn(row) {
          result.replace_error(row, StoreDown("a track did not decode"))
        })
      })
      |> result.map(dict.from_list)
  }
}

fn track(store: Store, work: Work) -> Result(Option(Track), Failure) {
  use tracks <- result.map(tracks_of(store, [work]))
  dict.get(tracks, work) |> option.from_result
}

/// The statement that records the track of `work`, replacing what was, if
/// `when` (a `WHERE` clause, or nothing) holds. The table is named
/// `{tracks}`, and its state machine `{machine}`.
fn record_track(
  work: Work,
  track: Track,
  when when: String,
) -> #(String, List(pog.Value)) {
  let #(status, detail) = status_to(track.status)
  #("INSERT INTO {tracks} AS t
  (state_machine, work, tries, counted, retry_at, last, status, detail,
    recorded_at, recorded)
SELECT {machine}, $1, $2, $3, $4, $5, $6, $7, clock_timestamp(),
  nextval('{order}')" <> when <> "
ON CONFLICT (state_machine, work) DO UPDATE SET
  tries = excluded.tries, counted = excluded.counted,
  retry_at = excluded.retry_at, last = excluded.last, status = excluded.status,
  detail = excluded.detail, recorded_at = excluded.recorded_at,
  recorded = excluded.recorded", [
    pog.text(work_key(work)),
    pog.int(track.tries),
    pog.int(track.counted),
    pog.nullable(pog.timestamp, track.retry_at),
    pog.nullable(pog.text, option.map(track.last, why_text)),
    pog.text(status),
    pog.text(detail),
  ])
}

fn keep_track(store: Store, work: Work, track: Track) -> Result(Nil, Failure) {
  keeping_track(store.schema, work, track)
  |> query_in(store)
  |> execute(store)
  |> result.replace(Nil)
  |> result.map_error(query_failed)
}

/// The statement that records the track of `work` and schedules it so,
/// only while the work still waits at its place (`keep_track`).
fn keeping_track(
  schema: Schema,
  work: Work,
  track: Track,
) -> #(String, List(pog.Value)) {
  let #(state, ends) = case backend.scheduled(track) {
    backend.Paused(until) -> #("paused", Some(until))
    backend.Parked -> #("parked", None)
    _ -> #("free", None)
  }
  let #(recorded, values) =
    record_track(work, track, when: " WHERE EXISTS (SELECT 1 FROM scheduled)")
    |> with_order(schema)
  let count = list.length(values)
  let at = fn(i) { "$" <> int.to_string(count + i) }
  let #(scheduled, more) = case work {
    Deliver(_, line) -> #(
      "UPDATE {places} SET schedule = "
        <> at(1)
        <> ", ends = "
        <> at(2)
        <> ", holder = NULL
WHERE {holds} AND state_machine = {machine} AND source = "
        <> at(3)
        <> " AND partition = "
        <> at(4)
        <> " AND head = "
        <> at(5)
        <> " RETURNING 1",
      [
        pog.text(contract.name_text(line.of)),
        pog.text(contract.partition_text(line.partition)),
        pog.int(line.seq),
      ],
    )
    work.Call(call) -> #(
      "UPDATE {calls} SET schedule = "
        <> at(1)
        <> ", ends = "
        <> at(2)
        <> ", holder = NULL
WHERE {holds} AND state_machine = {machine} AND partition = "
        <> at(3)
        <> " AND seq = "
        <> at(4)
        <> " RETURNING 1",
      [pog.text(contract.partition_text(call.partition)), pog.int(call.seq)],
    )
    Fire(timer) -> #(
      "UPDATE {timers} SET schedule = "
        <> at(1)
        <> ", ends = "
        <> at(2)
        <> ", holder = NULL
WHERE {holds} AND state_machine = {machine} AND partition = "
        <> at(3)
        <> " AND signal = "
        <> at(4)
        <> " AND generation = "
        <> at(5)
        <> " AND status = 'armed' RETURNING 1",
      [
        pog.text(contract.partition_text(timer.partition)),
        pog.text(timer.signal),
        pog.int(timer.generation),
      ],
    )
  }
  // Work that no longer waits at its place (passed over, delivered,
  // fired) keeps the track it has.
  #(
    "{known}, scheduled AS (" <> scheduled <> ") " <> recorded,
    list.flatten([
      values,
      [pog.text(state), pog.nullable(pog.timestamp, ends)],
      more,
    ]),
  )
}

fn with_order(
  statement: #(String, List(pog.Value)),
  schema: Schema,
) -> #(String, List(pog.Value)) {
  // The sequence's name inside a text literal: a checked identifier.
  #(
    string.replace(
      statement.0,
      "{order}",
      "\"" <> schema.name <> "\".shire_track_order",
    ),
    statement.1,
  )
}

/// A person's retry: the work's track replaced and scheduled as
/// `keep_track` does, only while it waits at its place, parked (`act`).
fn unpark(store: Store, work: Work, track: Track) -> Result(Bool, Failure) {
  use conn, _ <- act(store, work, None)
  keeping_track(store.schema, work, track)
  |> query_in(store)
  |> pog.execute(conn)
  |> result.replace(Nil)
  |> result.map_error(fn(error) { Failed(Unanswered(describe(error))) })
}

/// A person's skip: the work passed over, the answer owed written and its
/// track recorded, only while it waits at its place, parked (`act`).
fn pass_over(
  store: Store,
  work: Work,
  track: Track,
  owed: Option(backend.Owed),
) -> Result(Bool, Failure) {
  let passing = case work {
    Deliver(_, line) -> pass_place(line)
    work.Call(call) -> #(
      "DELETE FROM {calls} WHERE state_machine = {machine} AND partition = $1 AND seq = $2",
      [pog.text(contract.partition_text(call.partition)), pog.int(call.seq)],
    )
    Fire(timer) -> spend_timer(timer.partition, timer.signal, timer.generation)
  }
  let owing = option.map(owed, fn(owed) { owed.partition })
  use conn, written <- act(store, work, owing)
  let failed = fn(error) { Failed(Unanswered(describe(error))) }
  use _ <- result.try(
    passing
    |> query_in(store)
    |> pog.execute(conn)
    |> result.map_error(failed),
  )
  use _ <- result.try(case owed, written {
    Some(owed), Some(written) -> write_owed(store, conn, owed, written)
    _, _ -> Ok(Nil)
  })
  record_track(work, track, when: "")
  |> with_order(store.schema)
  |> query_in(store)
  |> pog.execute(conn)
  |> result.replace(Nil)
  |> result.map_error(failed)
}

/// A person's act on `work`, in one transaction, only while the work still
/// waits at its place and its track is parked: `writes` writes it, given,
/// with an answer owed by the partition `owing`, how many lines that
/// partition wrote. Whether it wrote: if the work no longer waits there,
/// or is not parked, nothing is written. The locks are taken in the order
/// a turn and `keep_track` take them: the partition that owes the answer
/// first, as a turn of it locks it; then the work's own row, its place, its
/// timer or its call; then its track.
fn act(
  store: Store,
  work: Work,
  owing: Option(Partition),
  writes: fn(pog.Connection, Option(Int)) -> Result(Nil, Stop),
) -> Result(Bool, Failure) {
  let done =
    transacted(store, fn(conn) {
      let failed = fn(error) { Failed(Unanswered(describe(error))) }
      use written <- result.try(case owing {
        None -> Ok(None)
        Some(partition) ->
          lock(store, conn, partition, backend.Unguarded)
          |> result.map(Some)
      })
      use waits <- result.try(
        waiting_row(work)
        |> query_in(store)
        |> pog.execute(conn)
        |> result.map_error(fn(error) {
          case error, owing {
            // The act's first statement: nothing of it reached the
            // database.
            pog.QueryTimeout, None -> Closed
            error, _ -> failed(error)
          }
        }),
      )
      use parked <- result.try(
        #(
          "SELECT 1 FROM {tracks} WHERE state_machine = {machine} AND work = $1
  AND status = 'parked' FOR UPDATE",
          [pog.text(work_key(work))],
        )
        |> query_in(store)
        |> pog.execute(conn)
        |> result.map_error(failed),
      )
      case waits.count, parked.count {
        1, 1 -> writes(conn, written) |> result.replace(True)
        // Nothing waits, parked, any more: nothing is written.
        _, _ -> Error(RolledBack(dynamic.nil()))
      }
    })
  case done {
    Ok(Ok(done)) -> Ok(done)
    Ok(Error(pog.TransactionRolledBack(RolledBack(_)))) -> Ok(False)
    Ok(Error(pog.TransactionRolledBack(Failed(failure)))) ->
      Error(StoreDown(turn_failure_reason(failure)))
    Ok(Error(pog.TransactionRolledBack(Closed))) ->
      Error(StoreDown(describe(pog.QueryTimeout)))
    Ok(Error(pog.TransactionQueryError(error))) ->
      Error(StoreDown(describe(error)))
    Error(reason) -> Error(StoreDown(reason))
  }
}

/// The statement that locks the row `work` waits at, if it still waits
/// there: its reader's place, at its line; its timer, armed as its
/// instance; or its call's row. The tables are named as `query_in` reads
/// them.
fn waiting_row(work: Work) -> #(String, List(pog.Value)) {
  case work {
    Deliver(_, line) -> #(
      "{known} SELECT 1 FROM {places} WHERE {holds} AND state_machine = {machine} AND source = $1
  AND partition = $2 AND head = $3 FOR UPDATE",
      [
        pog.text(contract.name_text(line.of)),
        pog.text(contract.partition_text(line.partition)),
        pog.int(line.seq),
      ],
    )
    work.Call(call) -> #(
      "{known} SELECT 1 FROM {calls} WHERE {holds} AND state_machine = {machine} AND partition = $1
  AND seq = $2 FOR UPDATE",
      [pog.text(contract.partition_text(call.partition)), pog.int(call.seq)],
    )
    Fire(timer) -> #(
      "{known} SELECT 1 FROM {timers} WHERE {holds} AND state_machine = {machine} AND partition = $1
  AND signal = $2 AND generation = $3 AND status = 'armed' FOR UPDATE",
      [
        pog.text(contract.partition_text(timer.partition)),
        pog.text(timer.signal),
        pog.int(timer.generation),
      ],
    )
  }
}

/// Write the answer owed to an ask or a call passed over, as the next
/// line of its partition's outbox, under the partition's lock, which the
/// skip took first: `written`, the lines the partition wrote before.
fn write_owed(
  store: Store,
  conn: pog.Connection,
  owed: backend.Owed,
  written: Int,
) -> Result(Nil, Stop) {
  let partition = contract.partition_text(owed.partition)
  let seq = written + 1
  let values = line_values(seq, owed.line, owed.chain)
  let placeholders =
    list.index_map(values, fn(_, i) { "$" <> int.to_string(i + 2) })
  let sql =
    "WITH counted AS (UPDATE "
    <> table(store.schema, "shire_partitions")
    <> " SET written = $2 WHERE state_machine = $"
    <> int.to_string(list.length(values) + 3)
    <> " AND partition = $1) INSERT INTO "
    <> table(store.schema, "shire_outbox")
    <> " (state_machine, partition, seq, cause, kind, addressee, name, topic, to_partition, ask_seq, outside, reply, body, root, depth, at) VALUES ($"
    <> int.to_string(list.length(values) + 3)
    <> ", $1, "
    <> string.join(placeholders, ", ")
    <> ", $"
    <> int.to_string(list.length(values) + 2)
    <> ")"
  list.fold(
    list.flatten([
      [pog.text(partition)],
      values,
      [
        pog.timestamp(owed.at),
        pog.text(contract.name_text(store.state_machine)),
      ],
    ]),
    pog.query(sql),
    pog.parameter,
  )
  |> pog.execute(conn)
  |> result.replace(Nil)
  |> result.map_error(fn(error) { Failed(Unanswered(describe(error))) })
}

fn set_aside(
  stores: Dict(Name, Store),
) -> Result(List(#(Work, Track)), Failure) {
  dict.values(stores)
  |> list.try_map(fn(store) {
    pog.query(
      "SELECT "
      <> track_columns
      <> ", "
      <> micros("recorded_at")
      <> ", recorded FROM "
      <> table(store.schema, "shire_tracks")
      <> " WHERE state_machine = $1 AND status <> 'open'",
    )
    |> pog.parameter(pog.text(contract.name_text(store.state_machine)))
    |> pog.returning({
      use track <- decode.then(track_decoder())
      use at <- decode.field(7, micros_decoder())
      use recorded <- decode.field(8, decode.int)
      decode.success(#(track, at, recorded))
    })
    |> execute(store)
    |> result.map_error(query_failed)
    |> result.try(fn(returned) {
      list.try_map(returned.rows, fn(row) {
        let #(track, at, recorded) = row
        track
        |> result.map(fn(track) { #(track, at, recorded) })
        |> result.replace_error(StoreDown("a track did not decode"))
      })
    })
  })
  |> result.map(fn(found) {
    list.flatten(found)
    |> list.sort(fn(a, b) {
      timestamp.compare(a.1, b.1) |> order.break_tie(int.compare(a.2, b.2))
    })
    |> list.map(fn(one) { one.0 })
  })
}

// Keys and texts of the library's own values.

/// A text that names a piece of work and no other.
fn work_key(work: Work) -> String {
  case work {
    Deliver(reader, line) ->
      fields([
        "deliver",
        contract.name_text(reader),
        contract.name_text(line.of),
        contract.partition_text(line.partition),
        int.to_string(line.seq),
      ])
    work.Call(call) ->
      fields([
        "call",
        contract.name_text(call.of),
        contract.partition_text(call.partition),
        int.to_string(call.seq),
      ])
    Fire(timer) ->
      fields([
        "fire",
        contract.name_text(timer.of),
        contract.partition_text(timer.partition),
        timer.signal,
        int.to_string(timer.generation),
      ])
  }
}

fn work_from_key(key: String) -> Result(Work, Nil) {
  use parts <- result.try(from_fields(key))
  case parts {
    ["deliver", reader, of, partition, seq] -> {
      use seq <- result.map(int.parse(seq))
      Deliver(
        contract.name(reader),
        LineId(contract.name(of), contract.partition(partition), seq),
      )
    }
    ["call", of, partition, seq] -> {
      use seq <- result.map(int.parse(seq))
      work.Call(LineId(contract.name(of), contract.partition(partition), seq))
    }
    ["fire", of, partition, signal, generation] -> {
      use generation <- result.map(int.parse(generation))
      Fire(TimerId(
        contract.name(of),
        contract.partition(partition),
        signal,
        generation,
      ))
    }
    _ -> Error(Nil)
  }
}

/// A text that names a root and no other.
fn root_key(root: Root) -> String {
  fields([
    contract.name_text(root.of),
    contract.partition_text(root.partition),
    contract.id_key(root.id),
  ])
}

fn root_from_key(key: String) -> Result(Root, Nil) {
  use parts <- result.try(from_fields(key))
  case parts {
    [of, partition, id] -> {
      use id <- result.map(backend.id_from_key(id))
      Root(contract.name(of), contract.partition(partition), id)
    }
    _ -> Error(Nil)
  }
}

fn why_text(why: Why(String)) -> String {
  fields(case why {
    work.Refused(refusal) -> ["refused", refusal]
    work.SetAside(because) -> ["set_aside", because]
    work.Conflict -> ["conflict"]
    work.NotWritten(shire.Busy) -> ["busy"]
    work.NotWritten(shire.Unavailable) -> ["unavailable"]
    work.NotWritten(shire.Crashed(reason)) -> ["crashed", reason]
    work.NotWritten(shire.Undecodable(reason)) -> ["undecodable", reason]
    work.Unknown(shire.CommitUnanswered(detail)) -> [
      "commit_unanswered",
      detail,
    ]
    work.TooDeep(depth) -> ["too_deep", int.to_string(depth)]
    work.NoSuchAsk(ask) -> [
      "no_such_ask",
      contract.name_text(ask.of),
      contract.partition_text(ask.partition),
      int.to_string(ask.seq),
    ]
  })
}

fn why_from_text(text: String) -> Result(Why(String), Nil) {
  use parts <- result.try(from_fields(text))
  case parts {
    ["refused", refusal] -> Ok(work.Refused(refusal))
    ["set_aside", because] -> Ok(work.SetAside(because))
    ["conflict"] -> Ok(work.Conflict)
    ["busy"] -> Ok(work.NotWritten(shire.Busy))
    ["unavailable"] -> Ok(work.NotWritten(shire.Unavailable))
    ["crashed", reason] -> Ok(work.NotWritten(shire.Crashed(reason)))
    ["undecodable", reason] -> Ok(work.NotWritten(shire.Undecodable(reason)))
    ["commit_unanswered", detail] ->
      Ok(work.Unknown(shire.CommitUnanswered(detail)))
    ["too_deep", depth] -> int.parse(depth) |> result.map(work.TooDeep)
    ["no_such_ask", of, partition, seq] -> {
      use seq <- result.map(int.parse(seq))
      work.NoSuchAsk(LineId(
        contract.name(of),
        contract.partition(partition),
        seq,
      ))
    }
    _ -> Error(Nil)
  }
}

/// A status as its kind and its detail.
fn status_to(status: work.Status) -> #(String, String) {
  case status {
    work.Open -> #("open", "")
    work.Parked(why:, since:) -> #(
      "parked",
      fields([why_text(why), nanoseconds_text(since)]),
    )
    work.Skipped(by:, because:, at:) -> #(
      "skipped",
      fields([by, because, nanoseconds_text(at)]),
    )
  }
}

fn status_from(status: String, detail: String) -> Result(work.Status, Nil) {
  case status {
    "open" -> Ok(work.Open)
    "parked" -> {
      use parts <- result.try(from_fields(detail))
      case parts {
        [why, since] -> {
          use why <- result.try(why_from_text(why))
          use since <- result.map(from_nanoseconds_text(since))
          work.Parked(why:, since:)
        }
        _ -> Error(Nil)
      }
    }
    "skipped" -> {
      use parts <- result.try(from_fields(detail))
      case parts {
        [by, because, at] -> {
          use at <- result.map(from_nanoseconds_text(at))
          work.Skipped(by:, because:, at:)
        }
        _ -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

fn nanoseconds_text(at: Timestamp) -> String {
  let #(seconds, nanoseconds) = timestamp.to_unix_seconds_and_nanoseconds(at)
  int.to_string(seconds * 1_000_000_000 + nanoseconds)
}

fn from_nanoseconds_text(text: String) -> Result(Timestamp, Nil) {
  use nanoseconds <- result.map(int.parse(text))
  timestamp.from_unix_seconds_and_nanoseconds(0, nanoseconds)
}

/// Texts as one text, each as its length in bytes and itself, so they are
/// read back in one way only.
fn fields(texts: List(String)) -> String {
  list.map(texts, fn(text) {
    int.to_string(bit_array.byte_size(bit_array.from_string(text)))
    <> ":"
    <> text
  })
  |> string.concat
}

fn from_fields(text: String) -> Result(List(String), Nil) {
  case text {
    "" -> Ok([])
    _ -> {
      use #(size, rest) <- result.try(string.split_once(text, ":"))
      use size <- result.try(int.parse(size))
      let bytes = bit_array.from_string(rest)
      use field <- result.try(bit_array.slice(bytes, 0, size))
      use rest <- result.try(bit_array.slice(
        bytes,
        size,
        bit_array.byte_size(bytes) - size,
      ))
      use field <- result.try(bit_array.to_string(field))
      use rest <- result.try(bit_array.to_string(rest))
      use others <- result.map(from_fields(rest))
      [field, ..others]
    }
  }
}

// Storage.

/// The kind of the Postgres backend and of its storages.
pub const kind = "postgres"

/// The document of the partition of a Postgres turn or query: its row of
/// the state machine's `shire_documents`, read and written in the turn's own
/// transaction. A query's cannot be written.
fn document(native: Dynamic) -> storage.Document {
  storage.Document(
    read: fn() {
      use PostgresTurn(connection:, schema:, state_machine:, partition:, ..) <- result.try(
        postgres_turn(native)
        |> result.replace_error(LoadFailed("not a Postgres backend's turn")),
      )
      let found =
        pog.query(
          "SELECT body FROM "
          <> table(schema, "shire_documents")
          <> " WHERE state_machine = $2 AND partition = $1",
        )
        |> pog.parameter(pog.text(contract.partition_text(partition)))
        |> pog.parameter(pog.text(contract.name_text(state_machine)))
        |> pog.returning(decode.field(0, decode.string, decode.success))
        |> pog.execute(connection)
      case found {
        Error(error) -> Error(LoadFailed(describe(error)))
        Ok(pog.Returned(rows: [], ..)) -> Ok(None)
        Ok(pog.Returned(rows: [body, ..], ..)) -> Ok(Some(body))
      }
    },
    writable: case postgres_turn(native) {
      Ok(PostgresTurn(writable:, ..)) -> writable
      Error(Nil) -> False
    },
    write: fn(body) {
      use
        PostgresTurn(
          connection:,
          schema:,
          state_machine:,
          partition:,
          writable:,
        )
      <- result.try(
        postgres_turn(native)
        |> result.replace_error(SaveFailed("not a Postgres backend's turn")),
      )
      case writable {
        False -> Error(SaveFailed("a query cannot save"))
        True ->
          pog.query(
            "INSERT INTO "
            <> table(schema, "shire_documents")
            <> " AS d (state_machine, partition, body) VALUES ($3, $1, $2)
ON CONFLICT (state_machine, partition) DO UPDATE SET body = excluded.body",
          )
          |> pog.parameter(pog.text(contract.partition_text(partition)))
          |> pog.parameter(pog.text(body))
          |> pog.parameter(pog.text(contract.name_text(state_machine)))
          |> pog.execute(connection)
          |> result.replace(Nil)
          |> result.map_error(fn(error) { SaveFailed(describe(error)) })
      }
    },
  )
}

/// The turn is not a Postgres backend's.
pub type NotPostgres {
  NotPostgres
}

/// The connection an author's own SQL storage loads and saves with: in a
/// turn, the turn's transaction, so what it writes commits with the turn
/// or not at all; in a query (`system.read`), the state machine's pool, which
/// must only be read with. Never open a transaction on it, and never
/// swallow an error of a statement run on it: return it as `LoadFailed`
/// or `SaveFailed`. A swallowed error still aborts the turn, which then
/// writes nothing.
pub fn connection(turn: storage.Turn) -> Result(pog.Connection, NotPostgres) {
  postgres_turn(backend.native_of(turn))
  |> result.map(fn(turn) { turn.connection })
  |> result.replace_error(NotPostgres)
}

// Inspection, for tests.

/// Internal: what a partition holds outside its storage, as committed:
/// its records in the order of their ids' keys, its lines in order, and
/// its timers in the order of their signals.
@internal
pub fn snapshot(
  of backend: Backend,
  state_machine state_machine: Name,
  partition partition: Partition,
) -> Result(#(List(Record), List(#(Line, Chain)), List(Timer)), Failure) {
  use PostgresBackend(stores) <- result.try(
    postgres_backend(backend.native)
    |> result.replace_error(StoreDown("not a Postgres backend")),
  )
  use store <- result.try(running(stores, state_machine))
  let p = pog.text(contract.partition_text(partition))
  let machine = pog.text(contract.name_text(state_machine))
  let fail = fn(error) { StoreDown(describe(error)) }
  use records <- result.try(
    pog.query(
      "SELECT "
      <> record_select()
      <> " FROM "
      <> table(store.schema, "shire_records")
      <> " WHERE state_machine = $2 AND partition = $1",
    )
    |> pog.parameter(p)
    |> pog.parameter(machine)
    |> pog.returning({
      use id <- decode.field(0, decode.string)
      case backend.id_from_key(id) {
        Ok(id) -> record_decoder(id) |> decode.map(fn(record) { #(id, record) })
        Error(Nil) ->
          decode.failure(
            #(
              contract.id(id),
              unread_record(contract.id(id), timestamp.from_unix_seconds(0)),
            ),
            "a record's id",
          )
      }
    })
    |> execute(store)
    |> result.map_error(fail)
    |> result.map(fn(returned) {
      list.sort(returned.rows, fn(a, b) {
        string.compare(contract.id_key(a.0), contract.id_key(b.0))
      })
      |> list.map(fn(row) { row.1 })
    }),
  )
  use lines <- result.try(
    pog.query(
      "SELECT "
      <> line_columns
      <> " FROM "
      <> table(store.schema, "shire_outbox")
      <> " WHERE state_machine = $2 AND partition = $1 ORDER BY seq",
    )
    |> pog.parameter(p)
    |> pog.parameter(machine)
    |> pog.returning(line_decoder(state_machine))
    |> execute(store)
    |> result.map(fn(returned) {
      list.map(returned.rows, fn(stored) {
        #(backend.Line(stored.cause, stored.message), stored.chain)
      })
    })
    |> result.map_error(fail),
  )
  use timers <- result.map(
    pog.query(
      "SELECT "
      <> timer_columns
      <> " FROM "
      <> table(store.schema, "shire_timers")
      <> " WHERE state_machine = $2 AND partition = $1",
    )
    |> pog.parameter(p)
    |> pog.parameter(machine)
    |> pog.returning(timer_decoder())
    |> execute(store)
    |> result.map(fn(returned) {
      list.sort(returned.rows, fn(a, b) { string.compare(a.signal, b.signal) })
    })
    |> result.map_error(fail),
  )
  #(records, lines, timers)
}

/// A time read as microseconds since the Unix epoch: the queries here
/// select every time that way, whatever the driver is set to decode
/// timestamps as.
fn micros_decoder() -> Decoder(Timestamp) {
  use microseconds <- decode.map(decode.int)
  timestamp.from_unix_seconds_and_nanoseconds(0, microseconds * 1000)
}

/// What a store reported, as a text.
fn describe(error: pog.QueryError) -> String {
  case error {
    pog.ConstraintViolated(message:, constraint:, ..) ->
      "the constraint " <> constraint <> " was violated: " <> message
    pog.PostgresqlError(code:, name:, message:) ->
      case code, string.split_once(message, "\"" <> refusing) {
        // `known`'s refusal, as the cast that fails quotes it.
        "22P02", Ok(#(_, refusal)) -> string.drop_end(refusal, 1)
        _, _ -> code <> " " <> name <> ": " <> message
      }
    pog.UnexpectedArgumentCount(expected:, got:) ->
      "expected "
      <> int.to_string(expected)
      <> " arguments, got "
      <> int.to_string(got)
    pog.UnexpectedArgumentType(expected:, got:) ->
      "expected an argument of type " <> expected <> ", got " <> got
    pog.UnexpectedResultType(_) -> "a row did not decode"
    pog.QueryTimeout -> "the query timed out or its connection closed"
    pog.ConnectionUnavailable -> "no connection was available"
  }
}

// Foreign functions.

@external(erlang, "shire_postgres_ffi", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "shire_postgres_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)

@external(erlang, "shire_postgres_ffi", "postgres_turn")
fn postgres_turn(native: Dynamic) -> Result(PostgresTurn, Nil)

@external(erlang, "shire_postgres_ffi", "postgres_backend")
fn postgres_backend(native: Dynamic) -> Result(PostgresBackend, Nil)
