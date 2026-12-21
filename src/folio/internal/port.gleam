//// How a workflow reaches its data. `folio/port` exposes `Port`, `Step` and
//// `Failure` by alias, so only the functions there can make one.

import folio/error.{type Fault}
import folio/internal/coding.{type Codec}
import folio/internal/sql
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import pog

pub type Memory(db) {
  Memory(db: db)
}

pub type Postgres {
  Postgres(connection: pog.Connection)
}

pub type Step(c, s, d) {
  Step(command: c, before: s, change: d, after: s)
}

/// Why a port could not load or save.
pub opaque type Failure {
  Failure(ending: sql.Ending)
}

/// How a workflow loads and saves, and the codecs of the state and facts its
/// receipts keep, if they do.
pub opaque type Port(mode, c, s, f, d) {
  Port(
    load: fn(mode, c) -> Result(#(s, f), Fault),
    save: fn(mode, Step(c, s, d)) -> Result(mode, Fault),
    recorded: Option(#(Codec(s), Codec(f))),
  )
}

pub fn load(
  port: Port(mode, c, s, f, d),
  data: mode,
  command: c,
) -> Result(#(s, f), Fault) {
  port.load(data, command)
}

pub fn save(
  port: Port(mode, c, s, f, d),
  data: mode,
  step: Step(c, s, d),
) -> Result(mode, Fault) {
  port.save(data, step)
}

pub fn codecs(port: Port(mode, c, s, f, d)) -> Option(#(Codec(s), Codec(f))) {
  port.recorded
}

pub fn none() -> Port(mode, c, Nil, Nil, d) {
  Port(
    load: fn(_, _) { Ok(#(Nil, Nil)) },
    save: fn(data, _) { Ok(data) },
    recorded: None,
  )
}

pub fn memory(
  load: fn(db, c) -> #(s, f),
  save: fn(db, Step(c, s, d)) -> db,
) -> Port(Memory(db), c, s, f, d) {
  Port(
    load: fn(data: Memory(db), command) { Ok(load(data.db, command)) },
    save: fn(data: Memory(db), step) { Ok(Memory(save(data.db, step))) },
    recorded: None,
  )
}

pub fn postgres(
  load: fn(pog.Connection, c) -> Result(#(s, f), Failure),
  save: fn(pog.Connection, Step(c, s, d)) -> Result(Nil, Failure),
) -> Port(Postgres, c, s, f, d) {
  Port(
    load: fn(data: Postgres, command) {
      use <- watched
      load(data.connection, command)
    },
    save: fn(data: Postgres, step) {
      use <- watched
      save(data.connection, step) |> result.replace(data)
    },
    recorded: None,
  )
}

pub fn recorded(
  port: Port(mode, c, s, f, d),
  state: Codec(s),
  facts: Codec(f),
) -> Port(mode, c, s, f, d) {
  Port(..port, recorded: Some(#(state, facts)))
}

/// How a port's function ended, besides raising.
type Watched(a) {
  /// `dropped` is the first failure a helper made during the call.
  Returned(value: Result(a, Failure), dropped: Option(Failure))
  /// The driver raised on a value it cannot read or write. The connection
  /// is still good.
  Unreadable
}

/// Run a port's function. `raised` sees the first failure a helper made and
/// the error of a failed `let assert`, and may end the attempt; if it
/// returns, the exception goes on.
@external(erlang, "folio_ffi", "watch")
fn watch(
  work: fn() -> Result(a, Failure),
  raised: fn(Option(Failure), Option(pog.QueryError)) -> Nil,
) -> Watched(a)

@external(erlang, "folio_ffi", "remember")
fn remember(failure: Failure) -> Failure

pub fn watched(work: fn() -> Result(a, Failure)) -> Result(a, Fault) {
  case watch(work, retry_raised) {
    // A failure a helper made ends the turn even if the port dropped it.
    Returned(Error(failure), _) | Returned(Ok(_), Some(failure)) ->
      Error(sql.conclude(failure.ending))
    Returned(Ok(value), None) -> Ok(value)
    Unreadable -> Error(error.Port("a value the driver cannot read or write"))
  }
}

/// An exception that follows an error worth a retry is that error's.
fn retry_raised(
  dropped: Option(Failure),
  asserted: Option(pog.QueryError),
) -> Nil {
  let endings = [
    option.map(dropped, fn(failure) { failure.ending }),
    option.map(asserted, sql.ending),
  ]
  use ending <- list.each(option.values(endings))
  case ending {
    sql.Contention | sql.Loss -> {
      sql.conclude(ending)
      Nil
    }
    sql.Refusal(_) -> Nil
  }
}

/// The port broke its contract.
fn odd(reason: String) -> Failure {
  remember(Failure(sql.Refusal(error.Port(reason))))
}

/// The stored row is at fault, as one that does not decode is. Not remembered: a
/// port may build one before it knows it needs it, as an argument.
pub fn unexpected(reason: String) -> Failure {
  Failure(sql.Refusal(error.Corrupt(reason)))
}

fn failed(e: pog.QueryError) -> Failure {
  case e {
    pog.UnexpectedArgumentCount(..) | pog.UnexpectedArgumentType(..) ->
      odd("query parameters")
    _ -> remember(Failure(sql.ending(e)))
  }
}

pub fn rows(
  result: Result(pog.Returned(a), pog.QueryError),
) -> Result(List(a), Failure) {
  case result {
    Ok(returned) -> Ok(returned.rows)
    Error(e) -> Error(failed(e))
  }
}

pub fn optional(
  result: Result(pog.Returned(a), pog.QueryError),
) -> Result(Option(a), Failure) {
  use found <- result.try(rows(result))
  case found {
    [] -> Ok(None)
    [row] -> Ok(Some(row))
    _ -> Error(counted("read", list.length(found), "at most 1"))
  }
}

pub fn one(
  result: Result(pog.Returned(a), pog.QueryError),
) -> Result(a, Failure) {
  use found <- result.try(rows(result))
  case found {
    [row] -> Ok(row)
    _ -> Error(counted("read", list.length(found), "1"))
  }
}

pub fn wrote(
  result: Result(pog.Returned(a), pog.QueryError),
  expected: Int,
) -> Result(Nil, Failure) {
  case result {
    Ok(returned) if returned.count == expected -> Ok(Nil)
    Ok(returned) ->
      Error(counted("wrote", returned.count, int.to_string(expected)))
    Error(e) -> Error(failed(e))
  }
}

fn counted(verb: String, rows: Int, expected: String) -> Failure {
  odd(verb <> " " <> int.to_string(rows) <> " rows, expected " <> expected)
}

pub fn bigint(n: Int) -> Result(Int, Failure) {
  within(n, 9_223_372_036_854_775_807, "bigint")
}

pub fn integer(n: Int) -> Result(Int, Failure) {
  within(n, 2_147_483_647, "integer")
}

fn within(n: Int, most: Int, column: String) -> Result(Int, Failure) {
  case n >= -most - 1 && n <= most {
    True -> Ok(n)
    False -> Error(odd("an integer does not fit " <> column))
  }
}
