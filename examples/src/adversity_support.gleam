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
pub fn settle(
  work: fn() -> Result(a, error.Fault),
  attempts: Int,
) -> Result(a, error.Fault) {
  case work() {
    Error(fault) ->
      case transient(fault), attempts > 1 {
        True, True -> {
          process.sleep(5)
          settle(work, attempts - 1)
        }
        _, _ -> Error(fault)
      }
    ok -> ok
  }
}

pub fn transient(fault: error.Fault) -> Bool {
  case fault {
    error.Busy | error.Conflict | error.Uncertain | error.Storage(_) -> True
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
