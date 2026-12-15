//// The Postgres backend: every promise of the port (`canton/backend`) on
//// PostgreSQL, through `pog`.
////
//// ## Where things live
////
//// Each context has a schema of its own, and may have a database and a
//// pool of its own: a `Store` says which. Everything the library keeps for
//// a context lives in that context's schema, in tables named `canton_*`:
////
//// | Table                | Holds                                                      |
//// | -------------------- | ---------------------------------------------------------- |
//// | `canton_version`     | the version the tables are installed at                    |
//// | `canton_partitions`  | one row per partition: its lock, and how many lines it wrote |
//// | `canton_records`     | each command id recorded, with its digest and outcome      |
//// | `canton_outbox`      | each line a turn wrote, numbered per partition             |
//// | `canton_timers`      | one row per (partition, command), with its generation      |
//// | `canton_places`      | this context's place in each partition it reads, as reader |
//// | `canton_tracks`      | what is recorded of the tries of this context's work       |
//// | `canton_documents`   | the states a `document` storage keeps                      |
////
//// A reader's place in a source partition, and the tracks of its work,
//// live in the READER's schema: the delivery's turn commits in the
//// reader's database, and moving the place afterwards is the reader's own
//// bookkeeping, in a transaction of its own. A source's lines are read
//// from the source's `canton_outbox` through the SOURCE's own store. So
//// every statement on a context's tables runs through that context's own
//// pool, and a context's role needs exactly these grants on its own
//// schema, and none at all on another context's schema, whether it reads
//// that context or not:
////
//// - `USAGE` on the schema, and on its `canton_track_order` sequence;
//// - `SELECT` on `canton_version`;
//// - `SELECT` and `INSERT` on `canton_records` and `canton_outbox`, which
////   are written once and never changed;
//// - `SELECT`, `INSERT` and `UPDATE` on `canton_partitions`,
////   `canton_timers`, `canton_places` and `canton_tracks`, and on
////   `canton_documents` when the context keeps its states with `document`.
////
//// Nothing is ever deleted. The process that runs a reader holds the
//// source's store too, with the source's own role.
////
//// ## A turn
////
//// One transaction on the context's pool. Its first statement takes the
//// partition's row lock, with `lock_timeout` set inside that same
//// statement, and reads how many lines the partition wrote: a lock not
//// taken in time is `LockNotTaken`, and nothing was written. Then the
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
//// on these connections: pgo 0.20 does not notice a connection the server
//// closed, and queries on it fail until its process crashes and restarts
//// (see the tests).

import canton
import canton/backend.{
  type Backend, type Due, type Ending, type Failure, type Head, type Line,
  type Reading, type Record, type Session, type Stored, type Timer,
  type TimerChange, Backend, Commit, Due, Head, Installed, LockNotTaken,
  NotInstalled, OutcomeUnknown, Record, Rollback, Session, StoreDown, Stored,
  Timer, TurnCrashed,
}
import canton/contract.{type Codec, type Id, type Name, type Partition}
import canton/storage.{type Storage, LoadFailed, SaveFailed, Storage, Unreadable}
import canton/work.{
  type LineId, type Root, type TimerId, type Track, type Why, type Work, Deliver,
  Fire, LineId, Perform, Root, TimerId, Track,
}
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import pog

// The clock.

/// The system's wall clock: the one clock for a Postgres backend in
/// production. Tests give the backend a manual clock instead.
pub fn wall_clock() -> Timestamp {
  timestamp.system_time()
}

// Schemas.

/// The name of a context's schema, checked to be a plain lowercase SQL
/// identifier, and always quoted where it is written into SQL.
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

/// Where one context's tables are, and how this backend reaches them.
pub opaque type Store {
  Store(
    context: Name,
    connection: pog.Connection,
    schema: Schema,
    lock_budget: Int,
  )
}

/// The store of a context: its turns, its timers, its reading of others
/// and what others read of it, all in `schema`, through `connection`. The
/// partition lock is waited for at most 1 second (see `lock_budget`).
pub fn store(
  context context: Name,
  connection connection: pog.Connection,
  schema schema: Schema,
) -> Store {
  Store(context:, connection:, schema:, lock_budget: 1000)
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
  /// More than one store was given for this context.
  StoreGivenTwice(context: Name)
}

/// A Postgres backend over `stores`, one per context it runs or reads, on
/// `clock` (`wall_clock` in production).
pub fn backend(
  stores stores: List(Store),
  clock clock: fn() -> Timestamp,
) -> Result(Backend, BackendError) {
  use stores <- result.map(
    list.try_fold(stores, dict.new(), fn(found, store) {
      case dict.has_key(found, store.context) {
        True -> Error(StoreGivenTwice(store.context))
        False -> Ok(dict.insert(found, store.context, store))
      }
    }),
  )
  Backend(
    native: to_dynamic(PostgresBackend(stores)),
    kind:,
    now: clock,
    installation: fn(context) {
      use <- guarded
      use store <- result.try(running(stores, context))
      installation(store)
    },
    turn: fn(context, partition, work) {
      use store <- result.try(running(stores, context))
      turn(store, partition, work)
    },
    query: fn(context, partition) {
      case dict.get(stores, context) {
        Ok(store) ->
          to_dynamic(PostgresTurn(
            store.connection,
            store.schema,
            partition,
            False,
          ))
        Error(Nil) -> to_dynamic(Nil)
      }
    },
    recorded: fn(context, partition, id) {
      use <- guarded
      use store <- result.try(running(stores, context))
      recorded(store.connection, store.schema, partition, id)
    },
    heads: fn(reading, partition) {
      use <- guarded
      heads(stores, reading, partition)
    },
    advance: fn(reader, line) {
      use <- guarded
      use store <- result.try(running(stores, reader))
      advance(store.connection, store.schema, line)
    },
    line: fn(id) {
      use <- guarded
      use store <- result.try(running(stores, id.of))
      line(store, id)
    },
    due: fn(context, at) {
      use <- guarded
      use store <- result.try(running(stores, context))
      due(store, at)
    },
    spend: fn(timer) {
      use <- guarded
      use store <- result.try(running(stores, timer.of))
      spend(store.connection, store.schema, timer)
    },
    track: fn(work) {
      use <- guarded
      use store <- result.try(running(stores, owner(work)))
      track(store, work)
    },
    keep_track: fn(work, track) {
      use <- guarded
      use store <- result.try(running(stores, owner(work)))
      keep_track(store.connection, store.schema, work, track)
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
    contents: fn(context, partition) {
      use <- guarded
      use store <- result.try(running(stores, context))
      contents(store, partition)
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

/// The store of a context.
fn running(stores: Dict(Name, Store), context: Name) -> Result(Store, Failure) {
  dict.get(stores, context)
  |> result.replace_error(StoreDown(
    "the backend has no store for the context " <> contract.name_text(context),
  ))
}

/// The context whose schema keeps a piece of work's place, timer and
/// track: the reader's, the caller's, the timer's.
fn owner(work: Work) -> Name {
  case work {
    Deliver(reader, _) -> reader
    Perform(call) -> call.of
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
    partition: Partition,
    writable: Bool,
  )
}

// Installing.

/// One step of installing a context's tables, to apply in order with an
/// application's own migration tool: `sql` is one or more statements
/// separated by `;` and line breaks, for the schema given to `migrations`,
/// and ends by recording `version`.
pub type Migration {
  Migration(version: Int, name: String, sql: String)
}

/// The steps that install the library's tables in `schema`, oldest first.
/// The schema itself must exist. Applying a step twice is refused by the
/// database (its tables exist already) and changes nothing.
pub fn migrations(schema: Schema) -> List(Migration) {
  list.map(steps(schema), fn(step) {
    let #(version, name, statements) = step
    Migration(version:, name:, sql: string.join(statements, ";\n") <> ";\n")
  })
}

/// The version of the tables this module reads and writes.
const current_version = 1

fn current() -> Int {
  current_version
}

fn steps(schema: Schema) -> List(#(Int, String, List(String))) {
  let t = table(schema, _)
  [
    #(1, "canton tables", [
      "CREATE TABLE " <> t("canton_version") <> " (
  one boolean PRIMARY KEY DEFAULT true CHECK (one),
  version integer NOT NULL
)",
      "INSERT INTO " <> t("canton_version") <> " (version) VALUES (1)",
      "CREATE TABLE " <> t("canton_partitions") <> " (
  partition text PRIMARY KEY,
  written bigint NOT NULL
)",
      "CREATE TABLE " <> t("canton_records") <> " (
  partition text NOT NULL,
  id text NOT NULL,
  digest text NOT NULL,
  answer text,
  refusal text,
  origin text,
  root text,
  CHECK ((answer IS NULL) <> (refusal IS NULL)),
  CHECK ((origin IS NULL) <> (root IS NULL)),
  PRIMARY KEY (partition, id)
)",
      "CREATE TABLE " <> t("canton_outbox") <> " (
  partition text NOT NULL,
  seq bigint NOT NULL,
  cause text NOT NULL,
  kind text NOT NULL CHECK (kind IN ('fact', 'tell', 'ask', 'answer', 'call')),
  addressee text,
  name text,
  topic text,
  version integer,
  about text,
  ask_seq bigint,
  outside text,
  reply text CHECK (reply IN ('answered', 'refused', 'passed-over')),
  body text NOT NULL,
  root text NOT NULL,
  PRIMARY KEY (partition, seq)
)",
      "CREATE TABLE " <> t("canton_timers") <> " (
  partition text NOT NULL,
  command text NOT NULL,
  due timestamptz NOT NULL,
  generation bigint NOT NULL,
  status text NOT NULL CHECK (status IN ('armed', 'disarmed', 'fired')),
  root text NOT NULL,
  PRIMARY KEY (partition, command)
)",
      "CREATE INDEX canton_timers_armed ON "
        <> t("canton_timers")
        <> " (due) WHERE status = 'armed'",
      "CREATE TABLE " <> t("canton_places") <> " (
  source text NOT NULL,
  partition text NOT NULL,
  next bigint NOT NULL,
  PRIMARY KEY (source, partition)
)",
      "CREATE SEQUENCE " <> t("canton_track_order"),
      "CREATE TABLE " <> t("canton_tracks") <> " (
  work text PRIMARY KEY,
  tries integer NOT NULL,
  counted integer NOT NULL,
  retry_at timestamptz,
  last text,
  status text NOT NULL CHECK (status IN ('open', 'parked', 'skipped')),
  detail text NOT NULL,
  recorded_at timestamptz NOT NULL,
  recorded bigint NOT NULL
)",
      "CREATE INDEX canton_tracks_set_aside ON "
        <> t("canton_tracks")
        <> " (recorded_at, recorded) WHERE status <> 'open'",
      "CREATE TABLE " <> t("canton_documents") <> " (
  partition text PRIMARY KEY,
  body text NOT NULL
)",
    ]),
  ]
}

/// Why `install` installed nothing.
pub type InstallError {
  /// The tables are at a version newer than this module knows.
  NewerThanKnown(found: Int, known: Int)
  /// The database refused or did not answer; nothing was installed.
  InstallFailed(reason: String)
}

/// Install the library's tables in `schema`, creating the schema if it is
/// missing, for tests and simple setups: an application with a migration
/// tool applies `migrations` instead. Only the steps above the installed
/// version are applied, all in one transaction: installing again changes
/// nothing.
pub fn install(
  connection: pog.Connection,
  schema: Schema,
) -> Result(Nil, InstallError) {
  let installed =
    pog.transaction(connection, fn(conn) {
      let exec = fn(sql) {
        pog.query(sql)
        |> pog.execute(conn)
        |> result.map_error(fn(error) { InstallFailed(describe(error)) })
      }
      use _ <- result.try(exec(
        "SELECT 1 FROM (SELECT pg_advisory_xact_lock(hashtext('canton install "
        <> schema.name
        <> "'))) AS locked",
      ))
      use _ <- result.try(exec(
        "CREATE SCHEMA IF NOT EXISTS \"" <> schema.name <> "\"",
      ))
      use found <- result.try(
        pog.query(
          "SELECT CASE WHEN to_regclass('"
          <> table(schema, "canton_version")
          <> "') IS NULL THEN 0 ELSE 1 END",
        )
        |> pog.returning(decode.field(0, decode.int, decode.success))
        |> pog.execute(conn)
        |> result.map_error(fn(error) { InstallFailed(describe(error)) }),
      )
      use version <- result.try(case found.rows {
        [1] ->
          pog.query("SELECT version FROM " <> table(schema, "canton_version"))
          |> pog.returning(decode.field(0, decode.int, decode.success))
          |> pog.execute(conn)
          |> result.map(fn(returned) {
            list.first(returned.rows) |> result.unwrap(0)
          })
          |> result.map_error(fn(error) { InstallFailed(describe(error)) })
        _ -> Ok(0)
      })
      use <- bool.guard(
        version > current(),
        Error(NewerThanKnown(found: version, known: current())),
      )
      list.filter(steps(schema), fn(step) { step.0 > version })
      |> list.flat_map(fn(step) { step.2 })
      |> list.try_each(exec)
    })
  case installed {
    Ok(Nil) -> Ok(Nil)
    Error(pog.TransactionRolledBack(error)) -> Error(error)
    Error(pog.TransactionQueryError(error)) ->
      Error(InstallFailed(describe(error)))
  }
}

fn installation(store: Store) -> Result(backend.Installation, Failure) {
  let found =
    pog.query("SELECT version FROM " <> table(store.schema, "canton_version"))
    |> pog.returning(decode.field(0, decode.int, decode.success))
    |> pog.execute(store.connection)
  case found {
    Ok(pog.Returned(rows: [version], ..)) if version == current_version ->
      Ok(Installed)
    Ok(pog.Returned(rows: [version], ..)) ->
      Ok(NotInstalled(expected: current(), found: Some(version)))
    Ok(_) -> Ok(NotInstalled(expected: current(), found: None))
    // No such table, or no such schema.
    Error(pog.PostgresqlError(code: "42P01", ..))
    | Error(pog.PostgresqlError(code: "3F000", ..)) ->
      Ok(NotInstalled(expected: current(), found: None))
    Error(error) -> Error(StoreDown(describe(error)))
  }
}

// A turn.

/// How the work of a turn's transaction stopped short of a commit.
type Stop {
  /// The turn failed: roll back and say why.
  Failed(Failure)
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
  work: fn(Session) -> #(Ending, Dynamic),
) -> Result(Dynamic, Failure) {
  let reached = process.new_subject()
  let ran =
    rescue(fn() {
      pog.transaction(store.connection, fn(conn) {
        case in_transaction(store, conn, partition, work) {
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
    })
  let reached = process.receive(reached, 0) |> option.from_result
  case ran, reached {
    Ok(Ok(carried)), _ -> Ok(carried)
    // The callback stopped; its rollback, if it failed, still wrote
    // nothing: a transaction that never commits is never written.
    _, Some(Stopped(Failed(failure))) -> Error(failure)
    _, Some(Stopped(RolledBack(carried))) -> Ok(carried)
    // The commit was sent: the database answered with an error, so it
    // rolled back; or it did not answer, and the outcome is unknown.
    Ok(Error(pog.TransactionQueryError(error))), Some(CommitSent) ->
      case answered(error) {
        True -> Error(StoreDown(describe(error)))
        False -> Error(OutcomeUnknown(canton.CommitUnanswered(describe(error))))
      }
    Error(reason), Some(CommitSent) ->
      Error(OutcomeUnknown(canton.CommitUnanswered(reason)))
    // The connection was not checked out, or BEGIN failed.
    Ok(Error(pog.TransactionQueryError(error))), None ->
      Error(StoreDown(describe(error)))
    Ok(Error(pog.TransactionRolledBack(_))), _ ->
      Error(StoreDown("the turn's transaction rolled back"))
    Error(reason), None -> Error(StoreDown(reason))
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
  work: fn(Session) -> #(Ending, Dynamic),
) -> Result(Dynamic, Stop) {
  use written <- result.try(
    lock(store, conn, partition) |> result.map_error(Failed),
  )
  let session =
    Session(
      native: to_dynamic(PostgresTurn(conn, store.schema, partition, True)),
      recorded: fn(id) { recorded(conn, store.schema, partition, id) },
      timer: fn(command) { timer_row(conn, store.schema, partition, command) },
    )
  case rescue(fn() { work(session) }) {
    Error(reason) -> Error(Failed(TurnCrashed(reason)))
    Ok(#(Rollback, carried)) -> Error(RolledBack(carried))
    Ok(#(Commit(record:, lines:, timers:), carried)) -> {
      // These statements come after everything the storage did: if one
      // of its statements failed and the error was swallowed, the
      // transaction is aborted and these fail too, so it is never
      // reported as committed.
      use _ <- result.try(write_record(
        conn,
        store.schema,
        store.context,
        partition,
        record,
        written,
        lines,
      ))
      let root = root_key(backend.root_of(store.context, partition, record))
      use _ <- result.try(
        list.try_each(timers, fn(change) {
          change_timer(conn, store.schema, partition, change, root)
        }),
      )
      Ok(carried)
    }
  }
}

/// Take the partition's row lock, waiting at most the store's budget, and
/// read how many lines it wrote. The budget is set inside this statement:
/// no extra round trip, and a timeout means the lock was never taken.
fn lock(
  store: Store,
  conn: pog.Connection,
  partition: Partition,
) -> Result(Int, Failure) {
  let taken =
    pog.query(
      "INSERT INTO "
      <> table(store.schema, "canton_partitions")
      <> " AS p (partition, written)
SELECT $1, 0 FROM (SELECT set_config('lock_timeout', $2, true)) AS budget
ON CONFLICT (partition) DO UPDATE SET written = p.written
RETURNING written",
    )
    |> pog.parameter(pog.text(contract.partition_text(partition)))
    |> pog.parameter(pog.text(int.to_string(store.lock_budget)))
    |> pog.returning(decode.field(0, decode.int, decode.success))
    |> pog.execute(conn)
  case taken {
    Ok(pog.Returned(rows: [written], ..)) -> Ok(written)
    Ok(_) -> Error(StoreDown("the partition's lock row was not returned"))
    Error(pog.PostgresqlError(code: "55P03", ..)) -> Error(LockNotTaken)
    Error(error) -> Error(StoreDown(describe(error)))
  }
}

fn write_record(
  conn: pog.Connection,
  schema: Schema,
  context: Name,
  partition: Partition,
  record: Record,
  written: Int,
  lines: List(Line),
) -> Result(Nil, Stop) {
  let #(answer, refusal) = case record.outcome {
    backend.WasApplied(answer) -> #(Some(answer), None)
    backend.WasRefused(refusal) -> #(None, Some(refusal))
  }
  let #(origin, root) = case record.source {
    backend.Direct(origin) -> #(Some(origin), None)
    backend.Derived(root) -> #(None, Some(root_key(root)))
  }
  let record_values = [
    pog.text(contract.partition_text(partition)),
    pog.text(contract.id_key(record.id)),
    pog.text(record.digest),
    pog.nullable(pog.text, answer),
    pog.nullable(pog.text, refusal),
    pog.nullable(pog.text, origin),
    pog.nullable(pog.text, root),
  ]
  let root = root_key(backend.root_of(context, partition, record))
  let insert_record =
    "INSERT INTO "
    <> table(schema, "canton_records")
    <> " (partition, id, digest, answer, refusal, origin, root) VALUES ($1, $2, $3, $4, $5, $6, $7)"
  let #(sql, values) = case lines {
    [] -> #(insert_record, record_values)
    _ -> {
      let count = list.length(lines)
      let rows =
        list.index_map(lines, fn(line, index) {
          let base = 9 + index * 13
          let values = line_values(written + index + 1, line, root)
          let placeholders =
            list.index_map(values, fn(_, i) { "$" <> int.to_string(base + i) })
          #("($1, " <> string.join(placeholders, ", ") <> ")", values)
        })
      #(
        "WITH counted AS (UPDATE "
          <> table(schema, "canton_partitions")
          <> " SET written = $8 WHERE partition = $1), recorded AS ("
          <> insert_record
          <> ") INSERT INTO "
          <> table(schema, "canton_outbox")
          <> " (partition, seq, cause, kind, addressee, name, topic, version, about, ask_seq, outside, reply, body, root) VALUES "
          <> string.join(list.map(rows, fn(row) { row.0 }), ", "),
        list.flatten([
          record_values,
          [pog.int(written + count)],
          list.flat_map(rows, fn(row) { row.1 }),
        ]),
      )
    }
  }
  list.fold(values, pog.query(sql), pog.parameter)
  |> pog.execute(conn)
  |> result.replace(Nil)
  |> result.map_error(fn(error) { Failed(StoreDown(describe(error))) })
}

/// The values of a line's row after its partition: seq, cause, kind,
/// addressee, name, topic, version, about, ask_seq, outside, reply, body,
/// root.
fn line_values(seq: Int, line: Line, root: String) -> List(pog.Value) {
  let text = fn(value) { pog.nullable(pog.text, value) }
  let int = fn(value) { pog.nullable(pog.int, value) }
  let #(
    kind,
    addressee,
    name,
    topic,
    version,
    about,
    ask_seq,
    reply,
    outside,
    body,
  ) = case line.message {
    backend.Fact(of:, kind:, version:, about:, body:) -> #(
      "fact",
      None,
      Some(contract.name_text(of)),
      Some(kind),
      Some(version),
      Some(contract.partition_text(about)),
      None,
      None,
      None,
      body,
    )
    backend.Tell(to:, version:, partition:, body:) -> #(
      "tell",
      Some(contract.name_text(to)),
      None,
      None,
      Some(version),
      Some(contract.partition_text(partition)),
      None,
      None,
      None,
      body,
    )
    backend.Ask(to:, version:, partition:, body:) -> #(
      "ask",
      Some(contract.name_text(to)),
      None,
      None,
      Some(version),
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
    int(version),
    text(about),
    int(ask_seq),
    text(outside),
    pog.nullable(pog.text, reply),
    pog.text(body),
    pog.text(root),
  ]
}

fn change_timer(
  conn: pog.Connection,
  schema: Schema,
  partition: Partition,
  change: TimerChange,
  root: String,
) -> Result(Nil, Stop) {
  let query = case change {
    backend.Arm(command:, due:) ->
      pog.query(
        "INSERT INTO "
        <> table(schema, "canton_timers")
        <> " AS t (partition, command, due, generation, status, root)
VALUES ($1, $2, $3, 1, 'armed', $4)
ON CONFLICT (partition, command) DO UPDATE
SET due = excluded.due, generation = t.generation + 1, status = 'armed',
  root = excluded.root",
      )
      |> pog.parameter(pog.text(contract.partition_text(partition)))
      |> pog.parameter(pog.text(command))
      |> pog.parameter(pog.timestamp(due))
      |> pog.parameter(pog.text(root))
    backend.Disarm(command:) ->
      pog.query(
        "UPDATE "
        <> table(schema, "canton_timers")
        <> " SET status = 'disarmed' WHERE partition = $1 AND command = $2",
      )
      |> pog.parameter(pog.text(contract.partition_text(partition)))
      |> pog.parameter(pog.text(command))
  }
  pog.execute(query, conn)
  |> result.replace(Nil)
  |> result.map_error(fn(error) { Failed(StoreDown(describe(error))) })
}

fn recorded(
  conn: pog.Connection,
  schema: Schema,
  partition: Partition,
  id: Id,
) -> Result(Option(Record), Failure) {
  let found =
    pog.query(
      "SELECT id, "
      <> record_columns
      <> " FROM "
      <> table(schema, "canton_records")
      <> " WHERE partition = $1 AND id = $2",
    )
    |> pog.parameter(pog.text(contract.partition_text(partition)))
    |> pog.parameter(pog.text(contract.id_key(id)))
    |> pog.returning(record_decoder(id))
    |> pog.execute(conn)
  case found {
    Ok(pog.Returned(rows: [record, ..], ..)) -> Ok(Some(record))
    Ok(_) -> Ok(None)
    Error(error) -> Error(StoreDown(describe(error)))
  }
}

/// A record's source from its columns: an origin, or a root.
fn source_decoded(
  origin: Option(String),
  root: Option(String),
  then: fn(backend.Source) -> a,
) -> Decoder(a) {
  case origin, root {
    Some(origin), None -> decode.success(then(backend.Direct(origin)))
    None, Some(root) ->
      case root_from_key(root) {
        Ok(root) -> decode.success(then(backend.Derived(root)))
        Error(Nil) ->
          decode.failure(then(backend.Direct("")), "a record's root")
      }
    _, _ -> decode.failure(then(backend.Direct("")), "a record's source")
  }
}

/// The columns of a record after its id.
const record_columns = "digest, answer, refusal, origin, root"

/// A record of `id` from its columns: the id, then `record_columns`.
fn record_decoder(id: Id) -> Decoder(Record) {
  use digest <- decode.field(1, decode.string)
  use answer <- decode.field(2, decode.optional(decode.string))
  use refusal <- decode.field(3, decode.optional(decode.string))
  use origin <- decode.field(4, decode.optional(decode.string))
  use root <- decode.field(5, decode.optional(decode.string))
  let outcome = case answer, refusal {
    Some(answer), None -> Ok(backend.WasApplied(answer))
    None, Some(refusal) -> Ok(backend.WasRefused(refusal))
    _, _ -> Error(Nil)
  }
  case outcome {
    Ok(outcome) ->
      source_decoded(origin, root, fn(source) {
        Record(id:, digest:, outcome:, source:)
      })
    Error(Nil) ->
      decode.failure(
        Record(id, digest, backend.WasRefused(""), backend.Direct("")),
        "a record's outcome",
      )
  }
}

fn timer_row(
  conn: pog.Connection,
  schema: Schema,
  partition: Partition,
  command: String,
) -> Result(Option(Timer), Failure) {
  pog.query(
    "SELECT command, (extract(epoch FROM due) * 1000000)::bigint, generation, status, root FROM "
    <> table(schema, "canton_timers")
    <> " WHERE partition = $1 AND command = $2",
  )
  |> pog.parameter(pog.text(contract.partition_text(partition)))
  |> pog.parameter(pog.text(command))
  |> pog.returning(timer_decoder())
  |> pog.execute(conn)
  |> result.map(fn(returned) { list.first(returned.rows) |> option.from_result })
  |> result.map_error(fn(error) { StoreDown(describe(error)) })
}

/// A timer row from its columns: command, due, generation, status, root.
fn timer_decoder() -> Decoder(Timer) {
  use command <- decode.field(0, decode.string)
  use due <- decode.field(1, micros_decoder())
  use generation <- decode.field(2, decode.int)
  use status <- decode.field(3, decode.string)
  use root <- decode.field(4, decode.string)
  let status = case status {
    "armed" -> Ok(backend.Armed)
    "disarmed" -> Ok(backend.Disarmed)
    "fired" -> Ok(backend.Fired)
    _ -> Error(Nil)
  }
  case status, root_from_key(root) {
    Ok(status), Ok(root) ->
      decode.success(Timer(command, due, generation, status, root))
    _, _ ->
      decode.failure(
        Timer(
          command,
          due,
          generation,
          backend.Armed,
          Root(contract.name(""), contract.partition(""), contract.id("")),
        ),
        "a timer row",
      )
  }
}

// Lines.

const line_columns =
  "partition, seq, cause, kind, addressee, name, topic, version, about, ask_seq, outside, reply, body, root"

/// A line of `source`'s outbox, from its columns (`line_columns`).
fn line_decoder(source: Name) -> Decoder(Stored) {
  use partition <- decode.field(0, decode.string)
  use seq <- decode.field(1, decode.int)
  use cause <- decode.field(2, decode.string)
  use kind <- decode.field(3, decode.string)
  use addressee <- decode.field(4, decode.optional(decode.string))
  use name <- decode.field(5, decode.optional(decode.string))
  use topic <- decode.field(6, decode.optional(decode.string))
  use version <- decode.field(7, decode.optional(decode.int))
  use about <- decode.field(8, decode.optional(decode.string))
  use ask_seq <- decode.field(9, decode.optional(decode.int))
  use outside <- decode.field(10, decode.optional(decode.string))
  use reply <- decode.field(11, decode.optional(decode.string))
  use body <- decode.field(12, decode.string)
  use root <- decode.field(13, decode.string)
  let id = LineId(of: source, partition: contract.partition(partition), seq:)
  let message = case kind, addressee, name, topic, version, about, ask_seq {
    "fact", _, Some(of), Some(topic), Some(version), Some(about), _ ->
      Ok(backend.Fact(
        of: contract.name(of),
        kind: topic,
        version:,
        about: contract.partition(about),
        body:,
      ))
    "tell", Some(to), _, _, Some(version), Some(partition), _ ->
      Ok(backend.Tell(
        to: contract.name(to),
        version:,
        partition: contract.partition(partition),
        body:,
      ))
    "ask", Some(to), _, _, Some(version), Some(partition), _ ->
      Ok(backend.Ask(
        to: contract.name(to),
        version:,
        partition: contract.partition(partition),
        body:,
      ))
    "answer", Some(asker), _, _, _, Some(partition), Some(seq) -> {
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
    "call", _, _, _, _, _, _ ->
      case outside {
        Some(outside) -> Ok(backend.Call(outside:, body:))
        None -> Error(Nil)
      }
    _, _, _, _, _, _, _ -> Error(Nil)
  }
  case message, contract.id_from_key(cause), root_from_key(root) {
    Ok(message), Ok(cause), Ok(root) ->
      decode.success(Stored(id:, cause:, root:, message:))
    _, _, _ ->
      decode.failure(
        Stored(
          id:,
          cause: contract.id(cause),
          root: Root(source, id.partition, contract.id(cause)),
          message: backend.Call("", ""),
        ),
        "an outbox line",
      )
  }
}

fn heads(
  stores: Dict(Name, Store),
  reading: Reading,
  only: Option(Partition),
) -> Result(List(Head), Failure) {
  use reader <- result.try(running(stores, reading.reader))
  use source <- result.try(running(stores, reading.source))
  let only_text = option.map(only, contract.partition_text)
  // The reader's places, in its own schema.
  use places <- result.try(
    pog.query(
      "SELECT partition, next FROM "
      <> table(reader.schema, "canton_places")
      <> " WHERE source = $1 AND ($2::text IS NULL OR partition = $2)",
    )
    |> pog.parameter(pog.text(contract.name_text(reading.source)))
    |> pog.parameter(pog.nullable(pog.text, only_text))
    |> pog.returning({
      use partition <- decode.field(0, decode.string)
      use next <- decode.field(1, decode.int)
      decode.success(#(partition, next))
    })
    |> pog.execute(reader.connection)
    |> result.map(fn(returned) { returned.rows })
    |> result.map_error(fn(error) { StoreDown(describe(error)) }),
  )
  // The first line at or after each place that the reader reads, from the
  // source's outbox.
  use lines <- result.try(
    pog.query(
      "SELECT DISTINCT ON (o.partition) "
      <> prefixed("o.", line_columns)
      <> " FROM "
      <> table(source.schema, "canton_outbox")
      <> " o LEFT JOIN unnest($1::text[], $2::bigint[]) AS p(partition, next)
  ON p.partition = o.partition
WHERE o.seq >= coalesce(p.next, 1)
  AND ($3::text IS NULL OR o.partition = $3)
  AND ((o.kind = 'fact' AND (o.topic, o.version) IN
          (SELECT k, v FROM unnest($4::text[], $5::integer[]) AS f(k, v)))
    OR (o.kind IN ('tell', 'ask', 'answer') AND o.addressee = $6)
    OR (o.kind = 'call' AND $7::boolean))
ORDER BY o.partition, o.seq",
    )
    |> pog.parameter(pog.array(pog.text, list.map(places, fn(p) { p.0 })))
    |> pog.parameter(pog.array(pog.int, list.map(places, fn(p) { p.1 })))
    |> pog.parameter(pog.nullable(pog.text, only_text))
    |> pog.parameter(pog.array(pog.text, list.map(reading.kinds, fn(k) { k.0 })))
    |> pog.parameter(pog.array(pog.int, list.map(reading.kinds, fn(k) { k.1 })))
    |> pog.parameter(pog.text(contract.name_text(reading.reader)))
    |> pog.parameter(pog.bool(reading.source == reading.reader))
    |> pog.returning(line_decoder(reading.source))
    |> pog.execute(source.connection)
    |> result.map(fn(returned) { by_partition(returned.rows) })
    |> result.map_error(fn(error) { StoreDown(describe(error)) }),
  )
  let works = list.map(lines, backend.work_of(reading.reader, _))
  use tracks <- result.map(tracks_of(reader, works))
  list.map(lines, fn(line) {
    let work = backend.work_of(reading.reader, line)
    Head(line:, track: dict.get(tracks, work) |> option.from_result)
  })
}

fn prefixed(prefix: String, columns: String) -> String {
  string.split(columns, ", ")
  |> list.map(fn(column) { prefix <> column })
  |> string.join(", ")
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

fn advance(
  conn: pog.Connection,
  schema: Schema,
  line: LineId,
) -> Result(Nil, Failure) {
  move_place(line)
  |> query_in(schema)
  |> pog.execute(conn)
  |> result.replace(Nil)
  |> result.map_error(fn(error) { StoreDown(describe(error)) })
}

/// Move a place past `line`, never back. The table is named `{places}`, to
/// be filled in with the schema.
fn move_place(line: LineId) -> #(String, List(pog.Value)) {
  #(
    "INSERT INTO {places} AS p (source, partition, next) VALUES ($1, $2, $3)
ON CONFLICT (source, partition) DO UPDATE SET next = greatest(p.next, excluded.next)",
    [
      pog.text(contract.name_text(line.of)),
      pog.text(contract.partition_text(line.partition)),
      pog.int(line.seq + 1),
    ],
  )
}

/// Spend a timer's instance if it is still the armed one.
fn spend_timer(timer: TimerId) -> #(String, List(pog.Value)) {
  #(
    "UPDATE {timers} SET status = 'fired'
WHERE partition = $1 AND command = $2 AND generation = $3 AND status = 'armed'",
    [
      pog.text(contract.partition_text(timer.partition)),
      pog.text(timer.command),
      pog.int(timer.generation),
    ],
  )
}

/// A statement with its tables filled in for `schema`.
fn query_in(
  statement: #(String, List(pog.Value)),
  schema: Schema,
) -> pog.Query(Nil) {
  let sql =
    statement.0
    |> string.replace("{places}", table(schema, "canton_places"))
    |> string.replace("{timers}", table(schema, "canton_timers"))
    |> string.replace("{tracks}", table(schema, "canton_tracks"))
  list.fold(statement.1, pog.query(sql), pog.parameter)
}

fn line(store: Store, id: LineId) -> Result(Option(Stored), Failure) {
  pog.query(
    "SELECT "
    <> line_columns
    <> " FROM "
    <> table(store.schema, "canton_outbox")
    <> " WHERE partition = $1 AND seq = $2",
  )
  |> pog.parameter(pog.text(contract.partition_text(id.partition)))
  |> pog.parameter(pog.int(id.seq))
  |> pog.returning(line_decoder(id.of))
  |> pog.execute(store.connection)
  |> result.map(fn(returned) { list.first(returned.rows) |> option.from_result })
  |> result.map_error(fn(error) { StoreDown(describe(error)) })
}

fn unread(store: Store, readers: List(Name)) -> Result(List(Stored), Failure) {
  pog.query(
    "SELECT "
    <> line_columns
    <> " FROM "
    <> table(store.schema, "canton_outbox")
    <> " WHERE kind IN ('tell', 'ask', 'answer') AND NOT (addressee = ANY($1::text[]))",
  )
  |> pog.parameter(pog.array(pog.text, list.map(readers, contract.name_text)))
  |> pog.returning(line_decoder(store.context))
  |> pog.execute(store.connection)
  |> result.map(fn(returned) { by_partition(returned.rows) })
  |> result.map_error(fn(error) { StoreDown(describe(error)) })
}

// Contents.

/// Every partition of the store's context that a committed turn wrote, or
/// only `only`: its lines in order and its timer rows by command, all read
/// in one read-only transaction, so lines and timers are of one moment.
fn contents(
  store: Store,
  only: Option(Partition),
) -> Result(List(backend.Contents), Failure) {
  let only = pog.nullable(pog.text, option.map(only, contract.partition_text))
  let read =
    pog.transaction(store.connection, fn(conn) {
      let run = fn(query) {
        pog.execute(query, conn)
        |> result.map(fn(returned: pog.Returned(a)) { returned.rows })
      }
      use _ <- result.try(
        run(pog.query(
          "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY",
        )),
      )
      use partitions <- result.try(run(
        pog.query(
          "SELECT partition FROM "
          <> table(store.schema, "canton_partitions")
          <> " WHERE $1::text IS NULL OR partition = $1",
        )
        |> pog.parameter(only)
        |> pog.returning(decode.field(0, decode.string, decode.success)),
      ))
      use lines <- result.try(run(
        pog.query(
          "SELECT "
          <> line_columns
          <> " FROM "
          <> table(store.schema, "canton_outbox")
          <> " WHERE $1::text IS NULL OR partition = $1",
        )
        |> pog.parameter(only)
        |> pog.returning(line_decoder(store.context)),
      ))
      use timers <- result.map(run(
        pog.query(
          "SELECT command, (extract(epoch FROM due) * 1000000)::bigint, generation, status, root, partition FROM "
          <> table(store.schema, "canton_timers")
          <> " WHERE $1::text IS NULL OR partition = $1",
        )
        |> pog.parameter(only)
        |> pog.returning({
          use timer <- decode.then(timer_decoder())
          use partition <- decode.field(5, decode.string)
          decode.success(#(partition, timer))
        }),
      ))
      #(partitions, lines, timers)
    })
  case read {
    Error(pog.TransactionRolledBack(error))
    | Error(pog.TransactionQueryError(error)) ->
      Error(StoreDown(describe(error)))
    Ok(#(partitions, lines, timers)) -> {
      // Grouped once, so the read grows with the lines and timers, not
      // with them times the partitions.
      let lines =
        list.group(by_partition(lines), fn(line) {
          contract.partition_text(line.id.partition)
        })
      let timers = list.group(timers, fn(one) { one.0 })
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
              |> list.sort(fn(a, b) { string.compare(a.command, b.command) }),
          )
        }),
      )
    }
  }
}

// Timers.

fn due(store: Store, at: Timestamp) -> Result(List(Due), Failure) {
  use armed <- result.try(
    pog.query(
      "SELECT partition, command, generation, (extract(epoch FROM due) * 1000000)::bigint FROM "
      <> table(store.schema, "canton_timers")
      <> " WHERE status = 'armed' AND due <= $1",
    )
    |> pog.parameter(pog.timestamp(at))
    |> pog.returning({
      use partition <- decode.field(0, decode.string)
      use command <- decode.field(1, decode.string)
      use generation <- decode.field(2, decode.int)
      use due <- decode.field(3, micros_decoder())
      let timer =
        TimerId(
          of: store.context,
          partition: contract.partition(partition),
          command:,
          generation:,
        )
      decode.success(#(timer, due))
    })
    |> pog.execute(store.connection)
    |> result.map(fn(returned) { returned.rows })
    |> result.map_error(fn(error) { StoreDown(describe(error)) }),
  )
  use tracks <- result.map(tracks_of(
    store,
    list.map(armed, fn(one) { Fire(one.0) }),
  ))
  list.map(armed, fn(one) {
    Due(one.0, one.1, dict.get(tracks, Fire(one.0)) |> option.from_result)
  })
  |> list.sort(fn(a, b) {
    timestamp.compare(a.due, b.due)
    |> order.break_tie(string.compare(
      contract.partition_text(a.timer.partition),
      contract.partition_text(b.timer.partition),
    ))
    |> order.break_tie(string.compare(a.timer.command, b.timer.command))
  })
}

fn spend(
  conn: pog.Connection,
  schema: Schema,
  timer: TimerId,
) -> Result(Nil, Failure) {
  spend_timer(timer)
  |> query_in(schema)
  |> pog.execute(conn)
  |> result.replace(Nil)
  |> result.map_error(fn(error) { StoreDown(describe(error)) })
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
        <> table(store.schema, "canton_tracks")
        <> " WHERE work = ANY($1::text[])",
      )
      |> pog.parameter(pog.array(pog.text, list.map(works, work_key)))
      |> pog.returning(track_decoder())
      |> pog.execute(store.connection)
      |> result.map_error(fn(error) { StoreDown(describe(error)) })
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

/// Record a track, replacing what was. The table is named `{tracks}`.
fn record_track(work: Work, track: Track) -> #(String, List(pog.Value)) {
  let #(status, detail) = status_to(track.status)
  #(
    "INSERT INTO {tracks} AS t
  (work, tries, counted, retry_at, last, status, detail, recorded_at, recorded)
VALUES ($1, $2, $3, $4, $5, $6, $7, clock_timestamp(), nextval('{order}'))
ON CONFLICT (work) DO UPDATE SET
  tries = excluded.tries, counted = excluded.counted,
  retry_at = excluded.retry_at, last = excluded.last, status = excluded.status,
  detail = excluded.detail, recorded_at = excluded.recorded_at,
  recorded = excluded.recorded",
    [
      pog.text(work_key(work)),
      pog.int(track.tries),
      pog.int(track.counted),
      pog.nullable(pog.timestamp, track.retry_at),
      pog.nullable(pog.text, option.map(track.last, why_text)),
      pog.text(status),
      pog.text(detail),
    ],
  )
}

fn keep_track(
  conn: pog.Connection,
  schema: Schema,
  work: Work,
  track: Track,
) -> Result(Nil, Failure) {
  record_track(work, track)
  |> with_order(schema)
  |> query_in(schema)
  |> pog.execute(conn)
  |> result.replace(Nil)
  |> result.map_error(fn(error) { StoreDown(describe(error)) })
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
      "\"" <> schema.name <> "\".canton_track_order",
    ),
    statement.1,
  )
}

fn pass_over(
  store: Store,
  work: Work,
  track: Track,
  owed: Option(backend.Owed),
) -> Result(Nil, Failure) {
  let passing = case work {
    Deliver(_, line) -> move_place(line)
    Perform(call) -> move_place(call)
    Fire(timer) -> spend_timer(timer)
  }
  let done =
    pog.transaction(store.connection, fn(conn) {
      let failed = fn(error) { Failed(StoreDown(describe(error))) }
      use _ <- result.try(
        passing
        |> query_in(store.schema)
        |> pog.execute(conn)
        |> result.map_error(failed),
      )
      use _ <- result.try(case owed {
        None -> Ok(Nil)
        Some(owed) -> write_owed(store, conn, owed)
      })
      record_track(work, track)
      |> with_order(store.schema)
      |> query_in(store.schema)
      |> pog.execute(conn)
      |> result.map_error(failed)
    })
  case done {
    Ok(_) -> Ok(Nil)
    Error(pog.TransactionRolledBack(Failed(failure))) -> Error(failure)
    Error(pog.TransactionRolledBack(RolledBack(_))) ->
      Error(StoreDown("the skip rolled back"))
    Error(pog.TransactionQueryError(error)) -> Error(StoreDown(describe(error)))
  }
}

/// Write the answer owed to an ask passed over, as the next line of its
/// partition's outbox, under the partition's lock.
fn write_owed(
  store: Store,
  conn: pog.Connection,
  owed: backend.Owed,
) -> Result(Nil, Stop) {
  let partition = contract.partition_text(owed.partition)
  use written <- result.try(
    lock(store, conn, owed.partition) |> result.map_error(Failed),
  )
  let seq = written + 1
  let values = line_values(seq, owed.line, root_key(owed.root))
  let placeholders =
    list.index_map(values, fn(_, i) { "$" <> int.to_string(i + 2) })
  let sql =
    "WITH counted AS (UPDATE "
    <> table(store.schema, "canton_partitions")
    <> " SET written = $2 WHERE partition = $1) INSERT INTO "
    <> table(store.schema, "canton_outbox")
    <> " (partition, seq, cause, kind, addressee, name, topic, version, about, ask_seq, outside, reply, body, root) VALUES ($1, "
    <> string.join(placeholders, ", ")
    <> ")"
  list.fold([pog.text(partition), ..values], pog.query(sql), pog.parameter)
  |> pog.execute(conn)
  |> result.replace(Nil)
  |> result.map_error(fn(error) { Failed(StoreDown(describe(error))) })
}

fn set_aside(
  stores: Dict(Name, Store),
) -> Result(List(#(Work, Track)), Failure) {
  dict.values(stores)
  |> list.try_map(fn(store) {
    pog.query(
      "SELECT "
      <> track_columns
      <> ", (extract(epoch FROM recorded_at) * 1000000)::bigint, recorded FROM "
      <> table(store.schema, "canton_tracks")
      <> " WHERE status <> 'open'",
    )
    |> pog.returning({
      use track <- decode.then(track_decoder())
      use at <- decode.field(7, micros_decoder())
      use recorded <- decode.field(8, decode.int)
      decode.success(#(track, at, recorded))
    })
    |> pog.execute(store.connection)
    |> result.map_error(fn(error) { StoreDown(describe(error)) })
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
    Perform(call) ->
      fields([
        "perform",
        contract.name_text(call.of),
        contract.partition_text(call.partition),
        int.to_string(call.seq),
      ])
    Fire(timer) ->
      fields([
        "fire",
        contract.name_text(timer.of),
        contract.partition_text(timer.partition),
        timer.command,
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
    ["perform", of, partition, seq] -> {
      use seq <- result.map(int.parse(seq))
      Perform(LineId(contract.name(of), contract.partition(partition), seq))
    }
    ["fire", of, partition, command, generation] -> {
      use generation <- result.map(int.parse(generation))
      Fire(TimerId(
        contract.name(of),
        contract.partition(partition),
        command,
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
      use id <- result.map(contract.id_from_key(id))
      Root(contract.name(of), contract.partition(partition), id)
    }
    _ -> Error(Nil)
  }
}

fn why_text(why: Why) -> String {
  fields(case why {
    work.Refused(refusal) -> ["refused", refusal]
    work.Conflict -> ["conflict"]
    work.NotWritten(canton.Deferred(reason)) -> ["deferred", reason]
    work.NotWritten(canton.Busy) -> ["busy"]
    work.NotWritten(canton.Unavailable) -> ["unavailable"]
    work.NotWritten(canton.Crashed(reason)) -> ["crashed", reason]
    work.NotWritten(canton.Undecodable(reason)) -> ["undecodable", reason]
    work.Unknown(canton.CommitUnanswered(detail)) -> [
      "commit_unanswered",
      detail,
    ]
    work.NoSuchAsk(ask) -> [
      "no_such_ask",
      contract.name_text(ask.of),
      contract.partition_text(ask.partition),
      int.to_string(ask.seq),
    ]
  })
}

fn why_from_text(text: String) -> Result(Why, Nil) {
  use parts <- result.try(from_fields(text))
  case parts {
    ["refused", refusal] -> Ok(work.Refused(refusal))
    ["conflict"] -> Ok(work.Conflict)
    ["deferred", reason] -> Ok(work.NotWritten(canton.Deferred(reason)))
    ["busy"] -> Ok(work.NotWritten(canton.Busy))
    ["unavailable"] -> Ok(work.NotWritten(canton.Unavailable))
    ["crashed", reason] -> Ok(work.NotWritten(canton.Crashed(reason)))
    ["undecodable", reason] -> Ok(work.NotWritten(canton.Undecodable(reason)))
    ["commit_unanswered", detail] ->
      Ok(work.Unknown(canton.CommitUnanswered(detail)))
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

/// A storage that keeps a partition's whole state as one row of the
/// context's `canton_documents`, written with `codec`, in the turn's own
/// transaction: `save` writes the state the turn's changes lead to. A
/// partition with no row is in the state `initial`. Only a Postgres
/// backend's turns can load or save it.
pub fn document(
  codec codec: Codec(state),
  initial initial: state,
) -> Storage(state, command, change) {
  Storage(
    runs_on: kind,
    load: fn(turn, _need) {
      use PostgresTurn(connection:, schema:, partition:, ..) <- result.try(
        postgres_turn(storage.native(turn))
        |> result.replace_error(LoadFailed("not a Postgres backend's turn")),
      )
      let found =
        pog.query(
          "SELECT body FROM "
          <> table(schema, "canton_documents")
          <> " WHERE partition = $1",
        )
        |> pog.parameter(pog.text(contract.partition_text(partition)))
        |> pog.returning(decode.field(0, decode.string, decode.success))
        |> pog.execute(connection)
      case found {
        Error(error) -> Error(LoadFailed(describe(error)))
        Ok(pog.Returned(rows: [], ..)) -> Ok(initial)
        Ok(pog.Returned(rows: [body, ..], ..)) ->
          codec.decode(body)
          |> result.map_error(fn(error) { Unreadable(error.reason) })
      }
    },
    save: fn(turn, changed: storage.Changed(state, change)) {
      use PostgresTurn(connection:, schema:, partition:, writable:) <- result.try(
        postgres_turn(storage.native(turn))
        |> result.replace_error(SaveFailed("not a Postgres backend's turn")),
      )
      case writable, changed.changes {
        False, _ -> Error(SaveFailed("a query cannot save"))
        // Nothing changed: nothing to write.
        True, [] -> Ok(Nil)
        True, _ -> {
          pog.query(
            "INSERT INTO "
            <> table(schema, "canton_documents")
            <> " AS d (partition, body) VALUES ($1, $2)
ON CONFLICT (partition) DO UPDATE SET body = excluded.body",
          )
          |> pog.parameter(pog.text(contract.partition_text(partition)))
          |> pog.parameter(pog.text(codec.encode(changed.after)))
          |> pog.execute(connection)
          |> result.replace(Nil)
          |> result.map_error(fn(error) { SaveFailed(describe(error)) })
        }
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
/// or not at all; in a query (`system.read`), the context's pool, which
/// must only be read with. Never open a transaction on it, and never
/// swallow an error of a statement run on it: return it as `LoadFailed`
/// or `SaveFailed`. A swallowed error still aborts the turn, which then
/// writes nothing.
pub fn connection(turn: storage.Turn) -> Result(pog.Connection, NotPostgres) {
  postgres_turn(storage.native(turn))
  |> result.map(fn(turn) { turn.connection })
  |> result.replace_error(NotPostgres)
}

// Inspection, for tests.

/// Internal: what a partition holds outside its storage, as committed:
/// its records in the order of their ids' keys, its lines in order, and
/// its timers in the order of their commands.
@internal
pub fn snapshot(
  of backend: Backend,
  context context: Name,
  partition partition: Partition,
) -> Result(#(List(Record), List(Line), List(Timer)), Failure) {
  use PostgresBackend(stores) <- result.try(
    postgres_backend(backend.native)
    |> result.replace_error(StoreDown("not a Postgres backend")),
  )
  use store <- result.try(running(stores, context))
  let p = pog.text(contract.partition_text(partition))
  let fail = fn(error) { StoreDown(describe(error)) }
  use records <- result.try(
    pog.query(
      "SELECT id, "
      <> record_columns
      <> " FROM "
      <> table(store.schema, "canton_records")
      <> " WHERE partition = $1",
    )
    |> pog.parameter(p)
    |> pog.returning({
      use id <- decode.field(0, decode.string)
      case contract.id_from_key(id) {
        Ok(id) -> record_decoder(id) |> decode.map(fn(record) { #(id, record) })
        Error(Nil) ->
          decode.failure(
            #(
              contract.id(id),
              Record(
                contract.id(id),
                "",
                backend.WasRefused(""),
                backend.Direct(""),
              ),
            ),
            "a record's id",
          )
      }
    })
    |> pog.execute(store.connection)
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
      <> table(store.schema, "canton_outbox")
      <> " WHERE partition = $1 ORDER BY seq",
    )
    |> pog.parameter(p)
    |> pog.returning(line_decoder(context))
    |> pog.execute(store.connection)
    |> result.map(fn(returned) {
      list.map(returned.rows, fn(stored) {
        backend.Line(stored.cause, stored.message)
      })
    })
    |> result.map_error(fail),
  )
  use timers <- result.map(
    pog.query(
      "SELECT command, (extract(epoch FROM due) * 1000000)::bigint, generation, status, root FROM "
      <> table(store.schema, "canton_timers")
      <> " WHERE partition = $1",
    )
    |> pog.parameter(p)
    |> pog.returning(timer_decoder())
    |> pog.execute(store.connection)
    |> result.map(fn(returned) {
      list.sort(returned.rows, fn(a, b) { string.compare(a.command, b.command) })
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
      code <> " " <> name <> ": " <> message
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

@external(erlang, "canton_ffi", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "canton_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)

@external(erlang, "canton_postgres_ffi", "postgres_turn")
fn postgres_turn(native: Dynamic) -> Result(PostgresTurn, Nil)

@external(erlang, "canton_postgres_ffi", "postgres_backend")
fn postgres_backend(native: Dynamic) -> Result(PostgresBackend, Nil)
