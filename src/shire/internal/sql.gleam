//// The only SQL boundary. All identifiers come from a sealed declaration.
//// User values, including encoded keys, are always parameters.
////
//// Shire's statements with a fixed text are the files in
//// `internal/queries/sql`. Squirrel generates a function for each, and
//// `rows` and `count` run it. The statements in this module are written by
//// hand: they set up the transaction, name a schema, an engine or a revision,
//// or read the catalog. So is the receipt's lookup in `internal/postgres`,
//// which is part of the fence's statement.
////
//// A turn's search path holds the context's schema, for the port's queries,
//// and the application may have functions and operators there. PostgreSQL
//// looks in `pg_catalog` first and takes an exact match, so every call in
//// Shire's own statements must have exact argument types: cast a literal
//// where the function has other types too, and a number to the type beside
//// it. `test/crowded_check` finds a call that has not. This holds for the
//// files as well.

import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import pog
import shire/error.{type Fault}
import shire/internal/meter.{type Meter}
import shire/internal/protocol as p

/// The engine's retry signal: a serialization failure, deadlock, lock
/// timeout, lost connection before commit, or a write that found another
/// transaction's row. It is raised as a private term, never returned as a
/// `Fault`, and caught only where a transaction attempt ends: `retry` runs
/// the attempt again and turns exhaustion into `Busy`, and admission reads
/// it to narrow a lane. No fault an attempt returns, whatever its text, can
/// be taken for contention.
@external(erlang, "shire_ffi", "contend")
pub fn contend(conflict: Conflict) -> a

/// The connection failed before COMMIT was sent, so nothing was committed:
/// raised like `contend`, retried like it, but not read by admission as
/// contention.
@external(erlang, "shire_ffi", "lose")
fn lose() -> a

@external(erlang, "shire_ffi", "broke")
fn broke() -> a

/// The server takes no writes: the attempt ends as `Standby`, and its
/// connection is closed.
@external(erlang, "shire_ffi", "astray")
fn astray() -> a

/// What an attempt met that another one may not.
pub type Conflict {
  Serialization
  Deadlock
  Lock
  /// Another transaction's row or release came between.
  Overtaken
}

/// How one transaction attempt ended.
type Attempt(a) {
  Done(Result(a, Fault))
  Contended(Conflict)
  Lost
  /// The save broke a constraint that the decision named.
  Broken
}

/// How long a call tries.
pub type Pace {
  Pace(
    /// No attempt begins later than this after the call's start.
    begin: Int,
    /// What an attempt that began in time may take beyond that.
    finish: Int,
    /// How many attempts may be lost to contention. One that waited in vain
    /// for a lock counts as two.
    attempts: Option(Int),
  )
}

/// A caller's call: whatever it takes, for this many milliseconds.
pub fn within(ms: Int) -> Pace {
  Pace(ms, 0, None)
}

/// A worker's. The item keeps a lane from the others, and the queue offers it
/// again, so it gives up on contention early: after ten attempts, or five that
/// waited for a lock, or when 5 s have passed before one could begin. An
/// attempt that has begun keeps its own 5 s, for a turn that is slow.
/// `blocked_page` measures how long other items wait. With five attempts for
/// every conflict a context that is merely busy postponed so many items that no
/// instance of `lanes` kept its order.
pub const worker = Pace(5000, turn_ms, Some(10))

/// How long after its start a call has ended, whatever it waits for.
pub fn longest(pace: Pace) -> Int {
  pace.begin + pace.finish
}

/// Where a call's transactions run, and when it gives up, as times of
/// `clock`: everything has ended by `until`, and nothing is waited for and
/// no attempt begun after `begin`. One call has one of each, for all it does.
pub type Call {
  Call(
    pool: pog.Connection,
    schema: p.Schema,
    until: Int,
    begin: Int,
    attempts: Option(Int),
    /// How many transactions its context may have at once on this pool.
    places: Int,
    spent: Meter,
    /// An attempt ended as `Broken`, so the next ones can undo a save.
    marked: Bool,
  )
}

/// How many places a context has if its store does not say.
pub const usual_places = 16

/// A call that starts now.
pub fn call(
  pool: pog.Connection,
  schema: p.Schema,
  pace: Pace,
  spent: Meter,
) -> Call {
  let begin = clock() + pace.begin
  Call(
    pool:,
    schema:,
    until: begin + pace.finish,
    begin:,
    attempts: pace.attempts,
    places: usual_places,
    spent:,
    marked: False,
  )
}

/// The rest of a call whose receiver has acknowledged. Giving up now would
/// send the same message again, so an attempt may begin until the end.
pub fn acknowledged(call: Call) -> Call {
  Call(..call, begin: call.until)
}

@external(erlang, "shire_ffi", "driver")
fn driver(work: fn() -> a) -> Result(a, Nil)

@external(erlang, "shire_ffi", "attempt")
fn attempt(work: fn() -> Result(a, Fault)) -> Attempt(a)

pub opaque type Tx {
  Tx(conn: pog.Connection, until: Int, marked: Bool)
}

/// The turn's own connection, for a port's handle.
pub fn connection(tx: Tx) -> pog.Connection {
  tx.conn
}

/// What a query error means for the attempt it happened in.
pub type Ending {
  Contention(Conflict)
  Loss
  Refusal(Fault)
}

pub fn ending(e: pog.QueryError) -> Ending {
  case e {
    pog.PostgresqlError("40001", _, _) -> Contention(Serialization)
    pog.PostgresqlError("40P01", _, _) -> Contention(Deadlock)
    pog.PostgresqlError("55P03", _, _) -> Contention(Lock)
    _ ->
      case connection_lost(e) {
        True -> Loss
        False -> Refusal(refused(e))
      }
  }
}

/// End the attempt for a retry, or give the fault that ends the turn.
pub fn conclude(ending: Ending) -> Fault {
  case ending {
    Contention(conflict) -> contend(conflict)
    Loss -> lose()
    Refusal(fault) -> fault
  }
}

/// Whether the transaction on this connection can do nothing more: PostgreSQL
/// refuses every statement after a failed one, and a lost connection takes none.
pub fn over(connection: pog.Connection) -> Bool {
  case driver(fn() { pog.query("SELECT 1") |> pog.execute(connection) }) {
    Ok(Ok(_)) -> False
    Ok(Error(_)) | Error(Nil) -> True
  }
}

fn classify(e: pog.QueryError) -> Fault {
  conclude(ending(e))
}

/// The connection is gone or going: the statement did not run, and
/// neither will anything else in this transaction.
fn connection_lost(e: pog.QueryError) -> Bool {
  case e {
    pog.ConnectionUnavailable | pog.QueryTimeout -> True
    pog.PostgresqlError("25P03", _, _)
    | pog.PostgresqlError("57P0" <> _, _, _)
    | pog.PostgresqlError("08" <> _, _, _) -> True
    _ -> False
  }
}

fn refused(e: pog.QueryError) -> Fault {
  case e {
    pog.PostgresqlError(code, _, _) -> error.Storage(code)
    pog.ConstraintViolated(_, constraint, _) -> error.Constraint(constraint)
    pog.UnexpectedResultType(_) -> error.Corrupt("sql row")
    _ -> error.Internal("query parameters")
  }
}

/// The rows of a query. The query cannot answer with a fault, so its error
/// always ends the attempt by the rules above.
pub fn rows(
  tx: Tx,
  ask: fn(pog.Connection) -> Result(pog.Returned(a), pog.QueryError),
) -> Result(List(a), Fault) {
  use returned <- result.map(run(tx, ask))
  returned.rows
}

/// Like `count`, for the first statement of a turn that writes, before any code
/// of the application has run. If the server takes no writes, it is a standby.
///
/// Later the same code is a fault like any other: this server takes writes, so
/// the port made its own transaction read only, and will the next time too.
pub fn first(
  tx: Tx,
  ask: fn(pog.Connection) -> Result(pog.Returned(a), pog.QueryError),
) -> Result(Int, Fault) {
  case ask(tx.conn) {
    Ok(returned) -> Ok(returned.count)
    Error(pog.PostgresqlError("25006", _, _)) -> astray()
    Error(e) -> Error(classify(e))
  }
}

/// How a transaction begins. The isolation level goes with BEGIN, because each
/// statement of its own is one more round trip.
type Mode {
  /// As the session has it.
  Plain
  Isolated(level: String)
}

const serializable = Isolated("SERIALIZABLE, READ WRITE")

/// A standby has no serializable transactions and none that write, and says
/// 0A000 to either.
fn begin(tx: Tx, mode: Mode) -> Result(Nil, Fault) {
  let begin = case mode {
    Plain -> "BEGIN"
    Isolated(level) -> "BEGIN ISOLATION LEVEL " <> level
  }
  case pog.execute(pog.query(begin), tx.conn) {
    Error(pog.PostgresqlError("0A000", _, _)) -> astray()
    answer -> first(tx, fn(_) { answer }) |> result.replace(Nil)
  }
}

/// Like `rows`, for how many rows a statement wrote.
pub fn count(
  tx: Tx,
  ask: fn(pog.Connection) -> Result(pog.Returned(a), pog.QueryError),
) -> Result(Int, Fault) {
  use returned <- result.map(run(tx, ask))
  returned.count
}

fn run(
  tx: Tx,
  ask: fn(pog.Connection) -> Result(pog.Returned(a), pog.QueryError),
) -> Result(pog.Returned(a), Fault) {
  ask(tx.conn) |> result.map_error(classify)
}

fn query(
  tx: Tx,
  sql: String,
  args: List(pog.Value),
  decoder: d.Decoder(a),
) -> Result(List(a), Fault) {
  use db <- rows(tx)
  list.fold(args, pog.query(sql), pog.parameter)
  |> pog.returning(decoder)
  |> pog.execute(db)
}

fn exec(tx: Tx, sql: String, args: List(pog.Value)) -> Result(Int, Fault) {
  use db <- count(tx)
  list.fold(args, pog.query(sql), pog.parameter) |> pog.execute(db)
}

fn quoted(name: String) -> String {
  "\"" <> string.replace(name, "\"", "\"\"") <> "\""
}

@external(erlang, "shire_ffi", "with_connection")
fn with_connection(
  pool: pog.Connection,
  until: Int,
  work: fn(pog.Connection) -> a,
) -> Result(a, Nil)

/// How long one attempt may hold its connection, whatever the call's limit.
/// One that reaches it takes too long by itself: running it again would only
/// take as long again.
const turn_ms = 5000

@external(erlang, "shire_ffi", "clock")
fn clock() -> Int

@external(erlang, "shire_ffi", "left")
fn left(until: Int) -> Int

/// One attempt, until the call's deadline or its own, whichever is first.
/// The server cancels a statement a little before that, so the connection
/// stays good; the driver closes the connection when it comes, whatever is
/// outstanding. Nothing was committed then, or COMMIT was outstanding and the
/// answer is `Uncertain`.
fn transaction(
  call: Call,
  mode: Mode,
  work: fn(Tx) -> Result(a, Fault),
) -> Attempt(a) {
  let began = clock()
  let own = began + turn_ms
  let until = int.min(call.until, own)
  let over = case call.until <= own {
    True -> error.Busy
    False -> error.Storage("57014")
  }
  case connected(call, mode, until, work) {
    Lost ->
      case clock() >= until {
        True -> Done(Error(over))
        False -> Lost
      }
    Done(Error(error.Storage("57014"))) ->
      case timed_out(clock(), began, until) {
        True -> Done(Error(over))
        False -> Done(Error(error.Storage("57014")))
      }
    ended -> ended
  }
}

/// Whether a statement that was cancelled at this time had used up what it was
/// given (`allowance`). One that somebody else cancelled ends sooner, or in the
/// last part of the time, where `Busy` is as true: nothing was committed.
///
/// The line is at eight tenths of the time. PostgreSQL and Erlang measure it
/// by clocks that may differ by 1%, and each in whole milliseconds.
pub fn timed_out(at: Int, began: Int, until: Int) -> Bool {
  at >= until - { until - began } / 5 - 2
}

/// What the server gives a statement of what is left: nine tenths, so that
/// its cancellation arrives before the driver closes the connection.
/// PostgreSQL reads 0 as no limit.
pub fn allowance(left: Int) -> Int {
  int.max(1, left * 9 / 10)
}

/// After how much silence the server ends the session of an attempt that has
/// this much time left. A host that vanishes closes nothing, so without this
/// its session would keep the locks of its turn until TCP gives the host up.
///
/// It is longer than the attempt itself, by a tenth and 0.1 s: a host that
/// lives has always ended the attempt before.
pub fn silence(left: Int) -> Int {
  left + left / 10 + 100
}

/// Run the work between BEGIN and COMMIT, or ROLLBACK if it gives a fault or
/// raises. This is `pog.transaction`, which begins with a statement of its own
/// before anything can be said of the transaction.
///
/// If the rollback fails too, nobody knows what the connection is good for: the
/// attempt is lost, whatever the work raised.
fn between(
  tx: Tx,
  mode: Mode,
  work: fn() -> Result(a, Fault),
) -> Result(a, pog.TransactionError(Fault)) {
  use _ <- result.try(
    begin(tx, mode) |> result.map_error(pog.TransactionRolledBack),
  )
  let end = fn(sql) {
    pog.query(sql)
    |> pog.execute(tx.conn)
    |> result.map_error(pog.TransactionQueryError)
  }
  let ended =
    after_raise(work, fn() {
      case end("ROLLBACK") {
        Ok(_) -> Nil
        Error(_) -> lose()
      }
    })
  case ended {
    Ok(value) -> end("COMMIT") |> result.replace(value)
    Error(fault) -> {
      use _ <- result.try(end("ROLLBACK"))
      Error(pog.TransactionRolledBack(fault))
    }
  }
}

/// What the work returns. If it raises, `then` runs before the exception goes on.
@external(erlang, "shire_ffi", "after_raise")
fn after_raise(work: fn() -> a, then: fn() -> Nil) -> a

fn connected(
  call: Call,
  mode: Mode,
  until: Int,
  work: fn(Tx) -> Result(a, Fault),
) -> Attempt(a) {
  let spent = call.spent
  meter.stage(spent, meter.Connection)
  use <- attempt()
  // Only a callback that returned Ok can have sent COMMIT. The callback
  // runs synchronously in this process. Drain its private marker on every
  // return, including a failed BEGIN or ROLLBACK and a driver raise.
  let marker = process.new_subject()
  let response =
    driver(fn() {
      use conn <- with_connection(call.pool, until)
      let tx = Tx(conn, until, call.marked)
      use <- between(tx, mode)
      meter.count(spent, meter.Attempt)
      meter.stage(spent, meter.Running)
      use value <- result.map(work(tx))
      process.send(marker, Nil)
      meter.stage(spent, meter.Commit)
      value
    })
    |> result.flatten
  let committing = process.receive(marker, 0) == Ok(Nil)
  // One rule for a failure on the way to the database, returned or raised:
  // before COMMIT was sent nothing was committed, so the attempt is retried;
  // while COMMIT is outstanding the outcome is unknown.
  let failed = fn() {
    case committing {
      True -> Error(error.Uncertain)
      False -> lose()
    }
  }
  case response {
    Error(Nil) -> failed()
    Ok(Ok(value)) -> Ok(value)
    Ok(Error(pog.TransactionRolledBack(f))) -> Error(f)
    Ok(Error(pog.TransactionQueryError(e))) ->
      case connection_lost(e) {
        True -> failed()
        False -> Error(classify(e))
      }
  }
}

/// Run attempts until one is done or the call gives up. `tried` also spaces
/// them: up to 100 ms apart.
///
/// After a broken constraint the next attempt goes in front of those that wait
/// for a place and loses nothing of `attempts`: nobody was in the way. It happens
/// once in a call, because a marked attempt does not end so. If the call is over
/// by then, the attempt gets no place and the answer is `Busy`: nothing was
/// committed.
fn retry(
  call: Call,
  tried: Int,
  run: fn(Call, Bool) -> Attempt(a),
) -> Result(a, Fault) {
  meter.stage(call.spent, meter.Place)
  let ended = run(call, tried > 1 || call.marked)
  meter.stage(call.spent, meter.Rest)
  case ended {
    Contended(conflict) -> meter.count(call.spent, counted(conflict))
    Lost -> meter.count(call.spent, meter.Lost)
    Done(_) | Broken -> Nil
  }
  case ended {
    Done(result) -> result
    Broken -> retry(Call(..call, marked: True), tried, run)
    // It waited for the lock as long as many others take in all.
    Contended(Lock) -> again(call, tried + 1, run)
    Contended(_) | Lost -> again(call, tried, run)
  }
}

/// The next attempt after `tried`, if the call has one left.
fn again(
  call: Call,
  tried: Int,
  run: fn(Call, Bool) -> Attempt(a),
) -> Result(a, Fault) {
  case call.attempts {
    Some(most) if tried >= most -> Error(error.Busy)
    _ -> {
      let pause = int.random(2 + int.min(tried * tried, 100))
      process.sleep(int.min(pause, left(call.begin)))
      case left(call.begin) {
        0 -> Error(error.Busy)
        _ -> retry(call, tried + 1, run)
      }
    }
  }
}

fn counted(conflict: Conflict) -> meter.Count {
  case conflict {
    Serialization -> meter.Serialization
    Deadlock -> meter.Deadlock
    Lock -> meter.Lock
    Overtaken -> meter.Overtaken
  }
}

/// Admission keeps a queue for each. A worker's pace is the one that counts
/// attempts.
type Who {
  Caller
  Worker
}

fn who(call: Call) -> Who {
  case call.attempts {
    Some(_) -> Worker
    None -> Caller
  }
}

@external(erlang, "shire_admission", "with_slot")
fn slot(
  scope: #(pog.Connection, String),
  who: Who,
  again: Bool,
  most: Int,
  until: Int,
  work: fn() -> Attempt(a),
) -> Attempt(a)

/// Wait for a place of the context. `again` is an attempt that was admitted before.
fn placed(call: Call, again: Bool, work: fn() -> Attempt(a)) -> Attempt(a) {
  let scope = #(call.pool, call.schema.name)
  slot(scope, who(call), again, call.places, call.begin, work)
}

@external(erlang, "shire_admission", "with_key")
fn queued(
  key: #(pog.Connection, String, String),
  who: Who,
  until: Int,
  work: fn() -> Result(a, Fault),
) -> Result(a, Fault)

/// Wait for an instance's turn.
pub fn instance(
  call: Call,
  owner: String,
  work: fn() -> Result(a, Fault),
) -> Result(a, Fault) {
  meter.stage(call.spent, meter.Instance)
  queued(#(call.pool, call.schema.name, owner), who(call), call.begin, work)
}

fn attempts(
  call: Call,
  mode: Mode,
  work: fn(Tx) -> Result(a, Fault),
) -> Result(a, Fault) {
  use call, again <- retry(call, 1)
  use <- placed(call, again)
  transaction(call, mode, work)
}

/// A serializable transaction behind the release fence.
pub fn serial(call: Call, run: fn(Tx) -> Result(a, Fault)) -> Result(a, Fault) {
  use tx, _ <- stamped(call)
  run(tx)
}

/// Like `serial`, and also give the transaction's time: the database clock
/// in Unix milliseconds, read in the statement that holds the fence.
pub fn stamped(
  call: Call,
  run: fn(Tx, Int) -> Result(a, Fault),
) -> Result(a, Fault) {
  use tx, now, _ <- beside(call, "", "", [], d.success(Nil))
  run(tx, now)
}

/// The view that names this engine's tables. The migration of a newer engine
/// renames it.
const engine_view = "shire_engine_1"

fn revision_view(revision: Int) -> String {
  "shire_revision_" <> int.to_string(revision)
}

/// Like `stamped`, with more columns from a join in the same statement:
/// `columns` start with a comma, and `decoder` reads them from index 2.
///
/// The transaction says that it writes, so a pool whose sessions are read-only
/// by default serves turns and refuses every write outside of one.
pub fn beside(
  call: Call,
  columns: String,
  join: String,
  args: List(pog.Value),
  decoder: d.Decoder(b),
  run: fn(Tx, Int, b) -> Result(a, Fault),
) -> Result(a, Fault) {
  use tx <- attempts(call, serializable)
  use #(now, value) <- result.try(fence(
    tx,
    call.schema,
    columns,
    join,
    args,
    decoder,
  ))
  meter.stamp(call.spent, now)
  run(tx, now, value)
}

/// Like `stamped`, for an import of past events, which copies what it reads in
/// the application's tables. An erasure waits for it with `after_imports`. The
/// lock comes before the snapshot, so an import that an erasure did not wait for
/// reads what the application's tables hold after that.
pub fn importing(
  call: Call,
  run: fn(Tx, Int) -> Result(a, Fault),
) -> Result(a, Fault) {
  use tx <- attempts(call, serializable)
  use _ <- result.try(lock(tx, call.schema, "ROW EXCLUSIVE", 750))
  let nothing = d.success(Nil)
  use #(now, _) <- result.try(fence(tx, call.schema, "", "", [], nothing))
  meter.stamp(call.spent, now)
  run(tx, now)
}

/// Wait until every import that is under way has ended.
pub fn after_imports(call: Call) -> Result(Nil, Fault) {
  use tx <- attempts(call, serializable)
  lock(tx, call.schema, "SHARE", turn_ms)
}

fn lock(tx: Tx, schema: p.Schema, mode: String, ms: Int) -> Result(Nil, Fault) {
  let limit = int.min(ms, allowance(left(tx.until)))
  // Neither statement takes the transaction's snapshot.
  use _ <- result.try(
    exec(tx, "SET LOCAL lock_timeout = " <> int.to_string(limit), []),
  )
  let table = quoted(schema.name) <> ".shire_links"
  exec(tx, "LOCK TABLE " <> table <> " IN " <> mode <> " MODE", [])
  |> result.replace(Nil)
  |> result.map_error(absent)
}

/// One snapshot behind the release fence, in which PostgreSQL refuses every
/// write. Nothing depends on its COMMIT, so one that is lost is a lost
/// connection like any other.
pub fn snapshot(
  call: Call,
  run: fn(Tx) -> Result(a, Fault),
) -> Result(a, Fault) {
  use call, again <- retry(call, 1)
  use <- placed(call, again)
  let ended = {
    use tx <- transaction(call, Isolated("SERIALIZABLE, READ ONLY"))
    use _ <- result.try(fence(tx, call.schema, "", "", [], d.success(Nil)))
    run(tx)
  }
  case ended {
    Done(Error(error.Uncertain)) -> Lost
    _ -> ended
  }
}

/// Take the release fence, after the statement that sets the isolation level.
///
/// The statement names the engine and the revision this handle was built for,
/// and does three things at once:
///
/// - Names resolve in the current catalog. If either is gone, a release has
///   replaced it: `SchemaChanged`, before anything is loaded or taken.
/// - Reading a view locks its name until the transaction ends. A release's
///   rename waits for this transaction, and this statement waits for a rename
///   that is not committed. That wait is contention, bounded by the lock
///   timeout the prelude has already set.
/// - The prelude took the transaction's snapshot, which can be older than a
///   release that committed since. `pg_class`, read as data, follows that
///   snapshot: if it does not hold the name, this transaction would read the
///   previous release's rows, so it runs again.
fn fence(
  tx: Tx,
  schema: p.Schema,
  columns: String,
  join: String,
  args: List(pog.Value),
  decoder: d.Decoder(b),
) -> Result(#(Int, b), Fault) {
  use _ <- result.try(prelude(tx, schema))
  let name = revision_view(schema.revision)
  let view = quoted(schema.name) <> "." <> name
  use rows <- result.map(
    query(
      tx,
      "SELECT floor(date_part('epoch'::text,clock_timestamp())*1000::float8)::bigint,(SELECT relname::text='"
        <> name
        <> "' FROM pg_catalog.pg_class WHERE oid='"
        <> view
        <> "'::regclass::oid)"
        <> columns
        <> " FROM "
        <> quoted(schema.name)
        <> "."
        <> engine_view
        <> ","
        <> view
        <> join,
      args,
      {
        use now <- d.field(0, d.int)
        use held <- d.field(1, d.optional(d.bool))
        use value <- d.then(decoder)
        d.success(#(now, held, value))
      },
    )
    |> result.map_error(absent),
  )
  case rows {
    [#(now, Some(True), value)] -> #(now, value)
    _ -> contend(Overtaken)
  }
}

/// Before a save whose broken constraint the decision may answer.
///
/// Most saves break nothing, so an unmarked attempt pays nothing here and ends
/// in `undo`. That one also decided on a snapshot that may be older than the
/// row it ran into. The marked attempt has a new snapshot, decides again, and
/// can take its save back and go on. `before` runs only there.
pub fn mark(tx: Tx, before: fn() -> Result(Nil, Fault)) -> Result(Nil, Fault) {
  case tx.marked {
    True -> {
      use _ <- result.try(before())
      exec(tx, "SAVEPOINT shire_save", []) |> result.replace(Nil)
    }
    False -> Ok(Nil)
  }
}

/// After a save that broke such a constraint.
pub fn undo(tx: Tx) -> Result(Nil, Fault) {
  case tx.marked {
    True ->
      exec(tx, "ROLLBACK TO SAVEPOINT shire_save", []) |> result.replace(Nil)
    False -> broke()
  }
}

/// Run this and take back what it wrote. If it fails, the attempt ends and takes
/// all of it back.
pub fn trial(tx: Tx, run: fn() -> Result(Nil, Fault)) -> Result(Nil, Fault) {
  use _ <- result.try(exec(tx, "SAVEPOINT shire_trial", []))
  use _ <- result.try(run())
  exec(tx, "ROLLBACK TO SAVEPOINT shire_trial", []) |> result.replace(Nil)
}

/// Set the transaction's limits and scope. This names no table, so it never
/// waits: the lock timeout holds before anything can.
fn prelude(tx: Tx, schema: p.Schema) -> Result(Int, Fault) {
  let left = left(tx.until)
  let statement = allowance(left)
  let lock = int.min(750, statement)
  exec(
    tx,
    "SELECT pg_catalog.set_config('lock_timeout',$2::text,true),
      pg_catalog.set_config('statement_timeout',$3::text,true),
      pg_catalog.set_config('idle_in_transaction_session_timeout',$4::text,true),
      pg_catalog.set_config('search_path',$1::text,true),
      pg_catalog.set_config('shire.turn','on',true)",
    [
      pog.text(quoted(schema.name) <> ",pg_temp"),
      pog.text(int.to_string(lock)),
      pog.text(int.to_string(statement)),
      pog.text(int.to_string(silence(left))),
    ],
  )
}

/// A missing name: another release or engine is installed, or none is.
fn absent(fault: Fault) -> Fault {
  case fault {
    error.Storage("42P01") | error.Storage("3F000") -> error.SchemaChanged
    other -> other
  }
}

fn pair() -> d.Decoder(#(String, String)) {
  use a <- d.field(0, d.string)
  use b <- d.field(1, d.string)
  d.success(#(a, b))
}

// Column signature: name:type, '?' when nullable, '/collation' for
// collatable types, '=default', '+identity' and '!generated'.
const system_tables = [
  #("shire_formats", "workflow:text/C,revision:integer,shape:text/default", [
    "workflow",
  ]),
  #("shire_instances", "owner:text/C,turn:text/C", ["owner"]),
  #(
    "shire_pending",
    "id:text/C,due:bigint,machine:text/C,command:text/C,slot:text?/C,available:bigint=0,failures:integer=0,paused:boolean=false,reason:text/default=''::text,line:text?/C,place:integer=0,depth:integer",
    ["id"],
  ),
  #(
    "shire_journal",
    "id:text/C,owner:text/default,machine:text/default,command:text/default,moment:bigint,result:text/default,detail:text/default,trace:json,sent:text?/default,recorded_at:timestamp with time zone=statement_timestamp(),shard:smallint=get_byte(sha256(decode(replace(id, '\\'::text, '\\\\'::text), 'escape'::text)), 0)!s",
    ["shard", "id"],
  ),
  #("shire_erased", "digest:text/C,recorded_at:timestamp with time zone", [
    "digest",
  ]),
  #(
    "shire_obligations",
    "id:text/C,owner:text/C,asker:text?/C,sent:text?/default,turn:text?/C,result:text?/default,detail:text?/default,reply:text?/C",
    ["id"],
  ),
  #(
    "shire_links",
    "event:text/C,name:text/C,addresses:text[]/C,asks:boolean=false,since:bigint,ended:bigint?",
    ["event", "name"],
  ),
  #("shire_deployment", "one:boolean,id:text/default,copy:text?/default", [
    "one",
  ]),
]

// Indexes that serve correctness or the engine's hot paths. Extra ordinary
// indexes are allowed; extra unique ones change write semantics and are not.
const system_indexes = [
  #("shire_pending", "u|slot/C|btree"),
  #("shire_pending", "i|due,id/C|btree"),
  #("shire_pending", "i|line/C,place|btree|partial"),
  #("shire_journal", "i|recorded_at,id/C|btree|partial"),
  #("shire_obligations", "i|owner/C|btree|partial"),
]

const system_constraints = [
  #("shire_instances", "t||shire_recorded"),
  #("shire_pending", "u|slot|"),
]

/// The body of the function behind `shire_turn_recorded`, as the migration
/// writes it.
const recorded_check =
  " BEGIN
  IF NOT EXISTS (SELECT FROM {schema}.shire_journal
    WHERE shard = get_byte(sha256(decode(replace(NEW.turn, '\\'::text, '\\\\'::text), 'escape'::text)), 0)
      AND id = NEW.turn) THEN
    RAISE EXCEPTION 'the turn has no receipt' USING ERRCODE = 'foreign_key_violation',
      CONSTRAINT = 'shire_turn_recorded', DETAIL = NEW.turn; END IF; RETURN NULL; END "

fn sorted(items: List(#(String, String))) -> List(String) {
  list.map(items, fn(i) { i.0 <> "|" <> i.1 })
  |> list.sort(string.compare)
}

// Shire's own tables must be as this engine knows them: a renamed column or a
// dropped key must fail before serving. The application's tables are its own.
//
// These queries leave the context's schema out of the search path, for the
// rest of the transaction, so their calls need no exact argument types.
fn catalog(tx: Tx, schema: p.Schema) -> Result(Nil, Fault) {
  use _ <- result.try(
    exec(
      tx,
      "SELECT pg_catalog.set_config('search_path','pg_catalog,pg_temp',true)",
      [],
    ),
  )
  let args = [pog.text(schema.name)]
  use found <- result.try(query(
    tx,
    "
    SELECT c.relname::text,
      string_agg(a.attname||':'||pg_catalog.format_type(a.atttypid,a.atttypmod)||
        CASE WHEN a.attnotnull THEN '' ELSE '?' END||
        coalesce('/'||co.collname,'')||
        coalesce('='||pg_catalog.pg_get_expr(df.adbin,df.adrelid),'')||
        CASE WHEN a.attidentity IN ('a','d') THEN '+'||a.attidentity::text ELSE '' END||
        CASE WHEN a.attgenerated::text<>'' THEN '!'||a.attgenerated::text ELSE '' END,
        ',' ORDER BY a.attnum)||
      CASE WHEN c.relpersistence='p' THEN '' ELSE '|unlogged' END||
      CASE WHEN c.relrowsecurity THEN '|rls' ELSE '' END
    FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace ns ON c.relnamespace=ns.oid
    JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped
    LEFT JOIN pg_catalog.pg_collation co ON co.oid=a.attcollation
    LEFT JOIN pg_catalog.pg_attrdef df ON df.adrelid=a.attrelid AND df.adnum=a.attnum
    WHERE ns.nspname=$1::text AND c.relkind='r'
    GROUP BY c.oid,c.relname,c.relpersistence,c.relrowsecurity",
    args,
    pair(),
  ))
  use constraints <- result.try(query(
    tx,
    "
    SELECT c.relname::text, k.contype::text||'|'||
      coalesce((SELECT string_agg(a.attname,',' ORDER BY x.ord)
        FROM unnest(k.conkey) WITH ORDINALITY x(n,ord)
        JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid AND a.attnum=x.n),'')||'|'||
      CASE WHEN k.contype='f' THEN '?' WHEN k.contype<>'t' THEN ''
        ELSE coalesce((SELECT f.proname::text FROM pg_catalog.pg_trigger g
          JOIN pg_catalog.pg_proc f ON f.oid=g.tgfoid
          WHERE g.tgconstraint=k.oid AND g.tgenabled='O' AND g.tgtype=21 AND g.tgqual IS NULL
            AND g.tgattr=''::int2vector AND k.condeferred AND f.prosrc=$2::text),'?') END||
      CASE WHEN k.convalidated AND (k.contype='t' OR NOT k.condeferrable) THEN '' ELSE '|unsafe' END
    FROM pg_catalog.pg_constraint k JOIN pg_catalog.pg_class c ON k.conrelid=c.oid
    JOIN pg_catalog.pg_namespace ns ON ns.oid=c.relnamespace
    WHERE ns.nspname=$1::text AND (k.contype IN ('f','p','u','x')
      OR k.contype='t' AND k.conname='shire_turn_recorded')",
    [
      pog.text(schema.name),
      pog.text(string.replace(recorded_check, "{schema}", quoted(schema.name))),
    ],
    pair(),
  ))
  use indexes <- result.try(query(
    tx,
    "
    SELECT c.relname::text,
      CASE WHEN i.indisprimary THEN 'p' WHEN i.indisunique THEN 'u' ELSE 'i' END||'|'||
      coalesce((SELECT string_agg(coalesce(a.attname::text,'?')||coalesce('/'||co.collname,'')||
          CASE WHEN o.opcdefault THEN '' ELSE '#' END,',' ORDER BY x.ord)
        FROM unnest(i.indkey::int2[],i.indcollation::oid[],i.indclass::oid[])
          WITH ORDINALITY x(n,coll,cls,ord)
        LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid AND a.attnum=x.n AND x.n>0
        LEFT JOIN pg_catalog.pg_collation co ON co.oid=x.coll
        LEFT JOIN pg_catalog.pg_opclass o ON o.oid=x.cls),'')||'|'||m.amname||
      CASE WHEN i.indpred IS NULL THEN '' ELSE '|partial' END||
      CASE WHEN i.indisvalid AND i.indisready AND i.indislive AND i.indimmediate
        THEN '' ELSE '|unusable' END||
      CASE WHEN coalesce((pg_catalog.to_jsonb(i)->>'indnullsnotdistinct')::bool,false)
        THEN '|nulls' ELSE '' END
    FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid=i.indrelid
    JOIN pg_catalog.pg_namespace ns ON ns.oid=c.relnamespace
    JOIN pg_catalog.pg_class ix ON ix.oid=i.indexrelid
    JOIN pg_catalog.pg_am m ON m.oid=ix.relam
    WHERE ns.nspname=$1::text",
    args,
    pair(),
  ))
  let owned = fn(rows: List(#(String, String))) {
    list.filter(rows, fn(row) {
      list.any(system_tables, fn(t) { t.0 == row.0 })
    })
  }
  let keyed = fn(suffix: String, ending: String) {
    list.map(system_tables, fn(t) {
      let key =
        list.map(t.2, fn(column) {
          case column {
            // Neither is text, so neither has a collation.
            "one" | "shard" -> column
            _ -> column <> suffix
          }
        })
      #(t.0, "p|" <> string.join(key, ",") <> ending)
    })
  }
  let expected_constraints = list.append(keyed("", "|"), system_constraints)
  let expected_indexes = list.append(keyed("/C", "|btree"), system_indexes)
  let indexes = owned(indexes)
  case
    list.all(system_tables, fn(t) { list.contains(found, #(t.0, t.1)) })
    && sorted(owned(constraints)) == sorted(expected_constraints)
    && list.all(expected_indexes, list.contains(indexes, _))
    && list.all(indexes, fn(i) {
      string.starts_with(i.1, "i|") || list.contains(expected_indexes, i)
    })
  {
    True -> Ok(Nil)
    False -> Error(error.SchemaChanged)
  }
}

pub fn verify(call: Call) -> Result(Nil, Fault) {
  use tx <- serial(call)
  use _ <- result.try(integers(tx))
  use _ <- result.try(catalog(tx, call.schema))
  use _ <- result.try(formats(tx, call.schema))
  // The first store of a deployment gives it its identity.
  exec(
    tx,
    "INSERT INTO "
      <> quoted(call.schema.name)
      <> ".shire_deployment (one,id) VALUES (true,gen_random_uuid()::text) ON CONFLICT (one) DO NOTHING",
    [],
  )
  |> result.replace(Nil)
}

/// The deployment's identity, which every turn reads with its receipt.
pub fn deployment(tx: Tx) -> Result(String, Fault) {
  use found <- result.try(query(
    tx,
    "SELECT id FROM shire_deployment",
    [],
    d.at([0], d.string),
  ))
  list.first(found) |> result.replace_error(error.SchemaChanged)
}

/// Whether the driver refuses an integer past each type on this pool.
/// `shire_integers` makes it, for a pool that starts after Shire, unless
/// another module of the driver's setting takes the type after it. A refused
/// statement is never sent.
fn integers(tx: Tx) -> Result(Nil, Fault) {
  use #(kind, past) <- list.try_each([
    #("int8", 9_223_372_036_854_775_808),
    #("int4", 2_147_483_648),
    #("int2", 32_768),
  ])
  let asked =
    pog.query("SELECT $1::pg_catalog." <> kind <> "::text")
    |> pog.parameter(pog.int(past))
    |> pog.execute(tx.conn)
  case asked {
    Error(pog.UnexpectedArgumentType(..)) -> Ok(Nil)
    Error(e) -> Error(classify(e))
    Ok(_) ->
      Error(error.Internal(
        "this pool does not refuse an integer that its column cannot hold: start it after the application shire, and leave int8, int4 and int2 to shire_integers in the setting `modules` of pg_types",
      ))
  }
}

/// Each workflow's formats, and the revision they belong to. Other formats at
/// the revision this transaction already holds mean that the release's number
/// was forgotten. A row of another revision is history, and is replaced.
fn formats(tx: Tx, schema: p.Schema) -> Result(Nil, Fault) {
  let table = quoted(schema.name) <> ".shire_formats"
  use stored <- result.try(stored_formats(tx, schema))
  use #(workflow, shape) <- list.try_each(schema.contracts)
  case list.key_find(stored, workflow) {
    Ok(#(revision, known)) if revision == schema.revision ->
      case known == shape {
        True -> Ok(Nil)
        False -> Error(error.SchemaChanged)
      }
    _ ->
      exec(
        tx,
        "INSERT INTO "
          <> table
          <> "(workflow,revision,shape) VALUES ($1,$2,$3) ON CONFLICT(workflow) DO UPDATE SET revision=excluded.revision,shape=excluded.shape",
        [pog.text(workflow), pog.int(schema.revision), pog.text(shape)],
      )
      |> result.replace(Nil)
  }
}

fn stored_formats(
  tx: Tx,
  schema: p.Schema,
) -> Result(List(#(String, #(Int, String))), Fault) {
  let table = quoted(schema.name) <> ".shire_formats"
  query(tx, "SELECT workflow,revision,shape FROM " <> table, [], {
    use workflow <- d.field(0, d.string)
    use revision <- d.field(1, d.int)
    use shape <- d.field(2, d.string)
    d.success(#(workflow, #(revision, shape)))
  })
}

/// What a schema holds of Shire, whatever the revision.
pub type Installed {
  /// Not the tables of this engine.
  Absent
  /// Its tables, but not as it made them.
  Altered
  Installed(revision: Int, formats: List(#(String, #(Int, String))))
}

/// Look at a schema from code of any revision, and if Shire's tables are in
/// order, `read` them: one snapshot, in which PostgreSQL refuses every write.
pub fn survey(
  call: Call,
  read: fn(Tx) -> Result(List(a), Fault),
) -> Result(#(Installed, List(a)), Fault) {
  let schema = call.schema
  use call, _ <- retry(call, 1)
  use tx <- transaction(call, Isolated("REPEATABLE READ, READ ONLY"))
  use _ <- result.try(prelude(tx, schema))
  use names <- result.try(query(
    tx,
    "SELECT c.relname::text FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname::text=$1::text AND c.relkind::text='v'::text",
    [pog.text(schema.name)],
    d.at([0], d.string),
  ))
  let revision =
    list.find_map(names, fn(name) {
      case name {
        "shire_revision_" <> n -> int.parse(n)
        _ -> Error(Nil)
      }
    })
  case list.contains(names, engine_view), revision {
    True, Ok(revision) ->
      case catalog(tx, schema) {
        Error(error.SchemaChanged) -> Ok(#(Altered, []))
        Error(fault) -> Error(fault)
        Ok(Nil) -> {
          // The look at the catalog left the schema out of the search path.
          use _ <- result.try(prelude(tx, schema))
          use formats <- result.try(stored_formats(tx, schema))
          use found <- result.map(read(tx))
          #(Installed(revision, formats), found)
        }
      }
    _, _ -> Ok(#(Absent, []))
  }
}

/// A transaction of an erasure, behind the release fence. PostgreSQL does not
/// track its reads: a serializable one looks through all obligations, and the
/// turns beside it would have to run again. It meets a turn only over a row that
/// both of them write, and then one of the two runs again.
pub fn aside(call: Call, run: fn(Tx) -> Result(a, Fault)) -> Result(a, Fault) {
  use tx <- attempts(call, Isolated("REPEATABLE READ, READ WRITE"))
  use _ <- result.try(fence(tx, call.schema, "", "", [], d.success(Nil)))
  run(tx)
}

/// A page of pending work after this ID: ID, workflow, command and due time. It is
/// asked by code of another revision than the database's, so it checks the
/// engine's name only.
pub fn waiting(
  call: Call,
  after: String,
) -> Result(List(#(String, String, String, Int)), Fault) {
  use call, _ <- retry(call, 1)
  use tx <- transaction(call, Plain)
  use _ <- result.try(prelude(tx, call.schema))
  query(
    tx,
    "SELECT id,machine,command,due FROM "
      <> engine_view
      <> " CROSS JOIN shire_pending WHERE id>$1 ORDER BY id LIMIT 500",
    [pog.text(after)],
    {
      use id <- d.field(0, d.string)
      use workflow <- d.field(1, d.string)
      use command <- d.field(2, d.string)
      use due <- d.field(3, d.int)
      d.success(#(id, workflow, command, due))
    },
  )
  |> result.map_error(absent)
}
