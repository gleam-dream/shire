//// Time in examples that run on both stores. A memory store's clock is
//// set explicitly and moves only forward; PostgreSQL stamps every turn with
//// the database clock, so work armed after a turn
//// becomes due in real time and an example polls for it briefly, bounded by
//// a deadline, never with a long sleep.

import folio/error.{type Fault}
import folio/port
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

/// This many milliseconds after 1970, where a memory store's clock starts.
pub fn moment(ms: Int) -> Timestamp {
  timestamp.add(timestamp.unix_epoch, duration.milliseconds(ms))
}

/// The other way, for a time that Folio gave: it has whole milliseconds.
pub fn unix(time: Timestamp) -> Int {
  timestamp.difference(timestamp.unix_epoch, time) |> duration.to_milliseconds
}

@external(erlang, "check_ffi", "micros")
fn micros() -> Int

/// How a scenario reaches a logical time on either store. `set` moves a
/// memory store's clock and leaves a PostgreSQL store alone; `ready` waits
/// until at least `count` tickets are due, at most for five seconds.
pub type Clock(m) {
  Clock(
    set: fn(runtime.Store(m), Int) -> runtime.Store(m),
    ready: fn(runtime.Store(m), Int, Int) -> List(runtime.Ticket),
  )
}

pub fn memory() -> Clock(port.Memory(db)) {
  Clock(set: at, ready: fn(store, _, limit) {
    let assert Ok(tickets) = runtime.ready(store, limit)
    tickets
  })
}

pub fn database() -> Clock(port.Postgres) {
  Clock(set: fn(store, _) { store }, ready: ready)
}

/// Move a memory store's clock forward.
pub fn at(
  store: runtime.Store(port.Memory(db)),
  now: Int,
) -> runtime.Store(port.Memory(db)) {
  let assert Ok(store) = runtime.at(store, moment(now))
  store
}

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
        <> int.to_string(due - unix(a.time))
        <> string.drop_start(part, string.length(digits))
      })
    [] -> a.trace
  }
  runtime.Audit(..a, time: moment(0), trace: trace)
}
