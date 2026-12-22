//// Time in the PostgreSQL checks. The database stamps every turn with its
//// own clock, so work armed after a turn becomes due in
//// real time: poll for it briefly, bounded by a deadline, never a long sleep.

import folio/error.{type Fault}
import folio/internal/moment
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string

@external(erlang, "folio_test_ffi", "micros")
fn micros() -> Int

/// Poll until at least `count` tickets are ready, at most for five seconds.
pub fn ready(
  store: runtime.Store(m),
  count: Int,
  limit: Int,
) -> List(runtime.Ticket) {
  poll(store, count, limit, micros() + 5_000_000)
}

fn poll(
  store: runtime.Store(m),
  count: Int,
  limit: Int,
  deadline: Int,
) -> List(runtime.Ticket) {
  let assert Ok(tickets) = runtime.ready(store, limit)
  case list.length(tickets) >= count, micros() > deadline {
    True, _ -> tickets
    False, True -> panic as "work did not become due within five seconds"
    False, False -> {
      process.sleep(2)
      poll(store, count, limit, deadline)
    }
  }
}

/// An audit relative to its own time: the turn time becomes 0 and every
/// effect's due time in the trace counts from the turn. This compares a
/// PostgreSQL turn, stamped by the database, with the same turn in memory.
pub fn untimed(
  audit: Result(Option(runtime.Audit), Fault),
) -> Result(Option(runtime.Audit), Fault) {
  use found <- result.map(audit)
  use a <- option.map(found)
  let trace = case string.split(a.trace, "\"due\":") {
    [first, ..rest] ->
      list.fold(rest, first, fn(acc, part) {
        let digits =
          string.to_graphemes(part)
          |> list.take_while(fn(c) { string.contains("0123456789", c) })
          |> string.concat
        let assert Ok(due) = int.parse(digits)
        acc
        <> "\"due\":"
        <> int.to_string(due - moment.unix(a.time))
        <> string.drop_start(part, string.length(digits))
      })
    [] -> a.trace
  }
  runtime.Audit(..a, time: moment.timestamp(0), trace: trace)
}
