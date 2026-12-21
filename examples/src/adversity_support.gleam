//// Shared helpers for the adversity modules: concurrency, bounded waits,
//// raw SQL against the disposable cluster, and fault classification.

import folio/error
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/string
import pog

@external(erlang, "adversity_ffi", "env")
pub fn env(name: String) -> String

@external(erlang, "adversity_ffi", "millis")
pub fn millis() -> Int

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

/// Redeliver the same request on transient faults only. Anything else is
/// returned to the caller for assertion.
/// Retry transient faults for a budget of `attempts` quarter-seconds. A
/// count of quick retries is not a property: under a full gate on a busy
/// machine hundreds of callers on one key can stay Busy for longer.
pub fn settle(
  work: fn() -> Result(a, error.Fault),
  attempts: Int,
) -> Result(a, error.Fault) {
  settle_for(work, attempts * 250)
}

pub fn transient(fault: error.Fault) -> Bool {
  case fault {
    error.Busy | error.Uncertain | error.Storage(_) | error.Internal(_) -> True
    _ -> False
  }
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
  eventually(
    fn() { pog.query(statement) |> pog.returning(row) |> pog.execute(pool) },
    millis() + timeout_ms,
  )
}

pub fn scalar_eventually(
  pool: pog.Connection,
  statement: String,
  timeout_ms: Int,
) -> Int {
  let assert [n] =
    eventually(
      fn() {
        pog.query(statement)
        |> pog.returning(decode.at([0], decode.int))
        |> pog.execute(pool)
      },
      millis() + timeout_ms,
    )
  n
}

fn eventually(
  run: fn() -> Result(pog.Returned(a), pog.QueryError),
  deadline: Int,
) -> List(a) {
  case run() {
    Ok(pog.Returned(rows: rows, ..)) -> rows
    Error(e) ->
      case millis() > deadline {
        True -> panic as { "query kept failing: " <> string.inspect(e) }
        False -> {
          process.sleep(50)
          eventually(run, deadline)
        }
      }
  }
}

/// Redeliver on transient faults until a deadline, for outages that last
/// longer than a burst of conflicts, such as a database restart.
pub fn settle_for(
  work: fn() -> Result(a, error.Fault),
  timeout_ms: Int,
) -> Result(a, error.Fault) {
  settle_until(work, millis() + timeout_ms)
}

fn settle_until(
  work: fn() -> Result(a, error.Fault),
  deadline: Int,
) -> Result(a, error.Fault) {
  case work() {
    Error(fault) ->
      case transient(fault) && millis() < deadline {
        True -> {
          process.sleep(25)
          settle_until(work, deadline)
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
    eventually(
      fn() { pog.query(statement) |> pog.execute(pool) },
      millis() + timeout_ms,
    )
  Nil
}
