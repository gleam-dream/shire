//// Shared helpers for the adversity modules: concurrency, bounded waits,
//// raw SQL against the disposable cluster, and fault classification.

import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import pog
import shire/error

@external(erlang, "adversity_ffi", "env")
pub fn env(name: String) -> String

@external(erlang, "adversity_ffi", "millis")
pub fn millis() -> Int

@external(erlang, "adversity_ffi", "count_retry")
fn count_retry() -> Nil

/// How many times this VM redelivered a request on an expected fault.
@external(erlang, "adversity_ffi", "retries")
pub fn retries() -> Int

/// Print how many redeliveries the scenario needed.
pub fn report(scenario: String) -> Nil {
  io.println(
    scenario
    <> ": "
    <> int.to_string(retries())
    <> " redeliveries on expected faults",
  )
}

pub fn repeat(n: Int, f: fn(Int) -> a) -> List(a) {
  list.index_map(list.repeat(Nil, n), fn(_, i) { f(i) })
}

/// Start every job before collecting any reply.
pub fn concurrent(jobs: List(fn() -> a), timeout: Int) -> List(a) {
  list.map(jobs, fn(job) {
    let reply = process.new_subject()
    process.spawn(fn() { process.send(reply, job()) })
    reply
  })
  |> list.map(fn(reply) {
    case process.receive(reply, timeout) {
      Ok(value) -> value
      Error(_) -> panic as "a concurrent job did not answer in time"
    }
  })
}

/// The faults a scenario expects and redelivers on. Anything else is
/// returned to the scenario, which asserts it, so an intermittent bug is
/// not retried away.
pub type Expected {
  /// Callers racing for keys or lanes: a conflict that outlasted the
  /// engine's own retries, or admission refused, surfaces as `Busy`.
  Contention
  /// Hundreds of callers at once, on a machine that may stand still: the time of
  /// a call can also end while its COMMIT is outstanding, which is `Uncertain`.
  Crowd
  /// The database restarting or dropping connections: `Busy`, `Uncertain`
  /// for a commit whose acknowledgement was lost, and a statement refused
  /// with a connection (08) or shutdown (57P) SQLSTATE.
  Outage
}

pub fn expected(fault: error.Fault, kind: Expected) -> Bool {
  case kind, fault {
    _, error.Busy -> True
    Crowd, error.Uncertain | Outage, error.Uncertain -> True
    Outage, error.Storage(code) ->
      string.starts_with(code, "08") || string.starts_with(code, "57P")
    _, _ -> False
  }
}

/// Retry the faults `kind` expects for a budget of `attempts`
/// quarter-seconds. A count of quick retries is not a property: under a
/// full gate on a busy machine hundreds of callers on one key can stay Busy
/// for longer.
pub fn settle(
  work: fn() -> Result(a, error.Fault),
  attempts: Int,
  kind: Expected,
) -> Result(a, error.Fault) {
  settle_for(work, attempts * 250, kind)
}

pub fn until(probe: fn() -> Bool, timeout_ms: Int, what: String) -> Nil {
  let deadline = millis() + timeout_ms
  wait_until(probe, deadline, what)
}

fn wait_until(probe: fn() -> Bool, deadline: Int, what: String) -> Nil {
  case probe() {
    True -> Nil
    False ->
      case millis() > deadline {
        True -> panic as { "timed out: " <> what }
        False -> {
          process.sleep(10)
          wait_until(probe, deadline, what)
        }
      }
  }
}

pub fn sql(pool: pog.Connection, statement: String) -> Nil {
  case pog.execute(pog.query(statement), pool) {
    Ok(_) -> Nil
    Error(e) -> panic as { "sql failed: " <> string.inspect(e) }
  }
}

pub fn scalar(pool: pog.Connection, statement: String) -> Int {
  case
    pog.query(statement)
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(pool)
  {
    Ok(pog.Returned(rows: [n], ..)) -> n
    other -> panic as { "scalar failed: " <> string.inspect(other) }
  }
}

pub fn texts(pool: pog.Connection, statement: String) -> List(String) {
  case
    pog.query(statement)
    |> pog.returning(decode.at([0], decode.string))
    |> pog.execute(pool)
  {
    Ok(pog.Returned(rows: rows, ..)) -> rows
    other -> panic as { "query failed: " <> string.inspect(other) }
  }
}

pub fn pairs(
  pool: pog.Connection,
  statement: String,
) -> List(#(String, String)) {
  let row = {
    use a <- decode.field(0, decode.string)
    use b <- decode.field(1, decode.string)
    decode.success(#(a, b))
  }
  case pog.query(statement) |> pog.returning(row) |> pog.execute(pool) {
    Ok(pog.Returned(rows: rows, ..)) -> rows
    other -> panic as { "query failed: " <> string.inspect(other) }
  }
}

pub fn check(condition: Bool, what: String) -> Nil {
  case condition {
    True -> Nil
    False -> panic as { "violated: " <> what }
  }
}

/// The inclusive integers from first to last.
pub fn range(first: Int, last: Int) -> List(Int) {
  repeat(last - first + 1, fn(i) { first + i })
}

/// Like `pairs`, but retries for up to `timeout_ms` while the pool recovers
/// stale connections, for example right after a database restart.
pub fn pairs_eventually(
  pool: pog.Connection,
  statement: String,
  timeout_ms: Int,
) -> List(#(String, String)) {
  let row = {
    use a <- decode.field(0, decode.string)
    use b <- decode.field(1, decode.string)
    decode.success(#(a, b))
  }
  rows_eventually(
    fn() { pog.query(statement) |> pog.returning(row) |> pog.execute(pool) },
    timeout_ms,
  )
}

pub fn scalar_eventually(
  pool: pog.Connection,
  statement: String,
  timeout_ms: Int,
) -> Int {
  let assert [n] =
    rows_eventually(
      fn() {
        pog.query(statement)
        |> pog.returning(decode.at([0], decode.int))
        |> pog.execute(pool)
      },
      timeout_ms,
    )
  n
}

/// The rows of a query, tried again for up to `timeout_ms`.
pub fn rows_eventually(
  run: fn() -> Result(pog.Returned(a), pog.QueryError),
  timeout_ms: Int,
) -> List(a) {
  eventually(run, millis() + timeout_ms)
}

// pog raises on some of the errors a dying connection gives. Shire takes such
// a raise for a lost connection, and so does this.
@external(erlang, "shire_ffi", "driver")
fn driver(work: fn() -> a) -> Result(a, Nil)

fn eventually(
  run: fn() -> Result(pog.Returned(a), pog.QueryError),
  deadline: Int,
) -> List(a) {
  case driver(run) {
    Ok(Ok(pog.Returned(rows: rows, ..))) -> rows
    failed ->
      case millis() > deadline {
        True -> panic as { "query kept failing: " <> string.inspect(failed) }
        False -> {
          process.sleep(50)
          eventually(run, deadline)
        }
      }
  }
}

/// Redeliver on the faults `kind` expects until a deadline, for outages
/// that last longer than a burst of conflicts, such as a database restart.
pub fn settle_for(
  work: fn() -> Result(a, error.Fault),
  timeout_ms: Int,
  kind: Expected,
) -> Result(a, error.Fault) {
  settle_until(work, millis() + timeout_ms, kind)
}

fn settle_until(
  work: fn() -> Result(a, error.Fault),
  deadline: Int,
  kind: Expected,
) -> Result(a, error.Fault) {
  case work() {
    Error(fault) ->
      case expected(fault, kind) && millis() < deadline {
        True -> {
          count_retry()
          process.sleep(25)
          settle_until(work, deadline, kind)
        }
        False -> Error(fault)
      }
    ok -> ok
  }
}

pub fn sql_eventually(
  pool: pog.Connection,
  statement: String,
  timeout_ms: Int,
) {
  let _ =
    rows_eventually(
      fn() { pog.query(statement) |> pog.execute(pool) },
      timeout_ms,
    )
  Nil
}
