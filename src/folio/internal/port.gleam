//// How a workflow reaches its data. `folio/port` exposes `Port`, `Step` and
//// `Failure` by alias, so only the functions there can make one.

import folio/error.{type Fault}
import folio/internal/coding.{type Codec}
import folio/internal/meter
import folio/internal/sql
import gleam/bool
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import pog

pub type Memory(db) {
  Memory(db: db)
}

pub type Postgres {
  Postgres(connection: pog.Connection)
}

/// What `load` and `runtime.read` may do.
pub type Reading

/// What `save` may do.
pub type Writing

/// The turn's transaction, as one call of a port's function reaches it.
/// `locking` is for reads that lock rows.
pub opaque type Db(access) {
  Db(connection: pog.Connection, call: Reference, locking: Bool)
}

/// One query of the application, as Squirrel generates it.
pub type Query(a) =
  fn(pog.Connection) -> Result(pog.Returned(a), pog.QueryError)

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
    // With how many reads locked rows.
    load: fn(mode, c) -> Result(#(#(s, f), Int), Fault),
    save: fn(mode, Step(c, s, d)) -> Result(mode, Fault),
    recorded: Option(#(Codec(s), Codec(f))),
  )
}

pub fn load(
  port: Port(mode, c, s, f, d),
  data: mode,
  command: c,
) -> Result(#(#(s, f), Int), Fault) {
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
    load: fn(_, _) { Ok(#(#(Nil, Nil), 0)) },
    save: fn(data, _) { Ok(data) },
    recorded: None,
  )
}

pub fn memory(
  load: fn(db, c) -> #(s, f),
  save: fn(db, Step(c, s, d)) -> db,
) -> Port(Memory(db), c, s, f, d) {
  Port(
    load: fn(data: Memory(db), command) { Ok(#(load(data.db, command), 0)) },
    save: fn(data: Memory(db), step) { Ok(Memory(save(data.db, step))) },
    recorded: None,
  )
}

/// `check` names the constraint that a saved value breaks.
pub fn constrained(
  port: Port(Memory(db), c, s, f, d),
  check: fn(db) -> Result(Nil, String),
) -> Port(Memory(db), c, s, f, d) {
  let save = fn(data, step) {
    use saved: Memory(db) <- result.try(port.save(data, step))
    check(saved.db)
    |> result.map_error(error.Constraint)
    |> result.replace(saved)
  }
  Port(..port, save:)
}

pub fn postgres(
  load: fn(Db(Reading), c) -> Result(#(s, f), Failure),
  save: fn(Db(Writing), Step(c, s, d)) -> Result(Nil, Failure),
) -> Port(Postgres, c, s, f, d) {
  Port(
    load: fn(data: Postgres, command) {
      use call <- watched(data.connection)
      load(Db(data.connection, call, False), command)
    },
    save: fn(data: Postgres, step) {
      result.map(
        watched(data.connection, fn(call) {
          save(Db(data.connection, call, False), step)
        }),
        fn(_) { data },
      )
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
  Returned(value: Result(a, Failure), dropped: Option(Failure), locked: Int)
  /// The driver raised on a value it cannot read or write. The connection
  /// is still good.
  Unreadable
}

/// Run a port's function. `raised` sees the first failure a helper made and
/// the error of a failed `let assert`, and may end the attempt; if it
/// returns, the exception goes on.
@external(erlang, "folio_ffi", "watch")
fn watch(
  work: fn(Reference) -> Result(a, Failure),
  raised: fn(Option(Failure), Option(pog.QueryError)) -> Nil,
) -> Watched(a)

@external(erlang, "folio_ffi", "remember")
fn remember(failure: Failure) -> Failure

/// Gives what the function returned, and how many of its reads locked rows.
fn watched(
  connection: pog.Connection,
  work: fn(Reference) -> Result(a, Failure),
) -> Result(#(a, Int), Fault) {
  let raised = fn(dropped, asserted) {
    retry_raised(connection, dropped, asserted)
  }
  case watch(work, raised) {
    // The first failure that a helper made ends the turn, whatever the port
    // returned after it.
    Returned(_, Some(failure), _) | Returned(Error(failure), None, _) ->
      Error(sql.conclude(failure.ending))
    Returned(Ok(value), None, locked) -> Ok(#(value, locked))
    Unreadable -> Error(error.Port("a value the driver cannot read or write"))
  }
}

/// An exception that follows an error worth a retry is that error's.
///
/// A helper made `dropped`, so it is the driver's. `asserted` has only the shape
/// of a driver's error, which an error of the application may have too. A true
/// one worth a retry has ended the transaction, or its connection.
fn retry_raised(
  connection: pog.Connection,
  dropped: Option(Failure),
  asserted: Option(pog.QueryError),
) -> Nil {
  case option.map(dropped, fn(failure) { failure.ending }) {
    Some(ending) -> retry(ending, fn() { True })
    None -> Nil
  }
  case option.map(asserted, sql.ending) {
    Some(ending) -> retry(ending, fn() { sql.over(connection) })
    None -> Nil
  }
}

fn retry(ending: sql.Ending, believed: fn() -> Bool) -> Nil {
  case ending {
    sql.Contention(_) | sql.Loss ->
      case believed() {
        True -> {
          sql.conclude(ending)
          Nil
        }
        False -> Nil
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
  Failure(sql.Refusal(error.Corrupt(meter.of_a_port <> reason)))
}

/// The first failure that a helper made in this call of a port's function, or
/// an error if another call or none is running.
@external(erlang, "folio_ffi", "standing")
fn standing(call: Reference) -> Result(Option(Failure), Nil)

@external(erlang, "folio_ffi", "locked")
fn locked() -> Nil

pub fn locking(db: Db(Reading)) -> Db(Reading) {
  Db(..db, locking: True)
}

/// Whether the driver counted rows. Its type says Int, but it gives an atom for
/// COMMIT, ROLLBACK, SET, a savepoint and every other command that neither
/// reads nor writes rows.
@external(erlang, "erlang", "is_integer")
fn counts(count: Int) -> Bool

/// Folio's own check that a claim has its receipt, made at COMMIT. A port
/// meets it only by ending the transaction or by checking constraints early.
const turn_recorded = "folio_turn_recorded"

/// Run one query. After a failure nothing more is sent: the transaction may be
/// over, and a write would then commit by itself.
fn run(db: Db(access), query: Query(a)) -> Result(pog.Returned(a), Failure) {
  case standing(db.call) {
    Error(Nil) -> panic as "a port's database was used outside its turn"
    Ok(Some(failure)) -> Error(failure)
    Ok(None) -> {
      case db.locking {
        True -> locked()
        False -> Nil
      }
      case query(db.connection) {
        Ok(returned) ->
          case counts(returned.count) {
            True -> Ok(returned)
            False -> Error(odd("a statement that is not a query"))
          }
        Error(e) -> Error(failed(e))
      }
    }
  }
}

/// A function of `runtime.read`, watched as a port's `load` is.
pub fn reading(
  connection: pog.Connection,
  query: fn(Db(Reading)) -> Result(a, Failure),
) -> Result(a, Fault) {
  watched(connection, fn(call) { query(Db(connection, call, False)) })
  |> result.map(fn(read) { read.0 })
}

fn failed(e: pog.QueryError) -> Failure {
  case e {
    pog.UnexpectedArgumentCount(..) -> odd("query parameters")
    pog.UnexpectedArgumentType(expected:, ..) ->
      odd("a parameter does not fit " <> expected)
    pog.ConstraintViolated(constraint:, ..) if constraint == turn_recorded ->
      odd("a statement that is not a query")
    _ -> remember(Failure(sql.ending(e)))
  }
}

pub fn rows(db: Db(access), query: Query(a)) -> Result(List(a), Failure) {
  use returned <- result.try(run(db, query))
  case returned.count == list.length(returned.rows) {
    True -> Ok(returned.rows)
    False -> Error(odd("a read wrote rows"))
  }
}

pub fn optional(db: Db(access), query: Query(a)) -> Result(Option(a), Failure) {
  use found <- result.try(rows(db, query))
  case found {
    [] -> Ok(None)
    [row] -> Ok(Some(row))
    _ -> Error(counted("read", list.length(found), "at most 1"))
  }
}

pub fn one(db: Db(access), query: Query(a)) -> Result(a, Failure) {
  use found <- result.try(rows(db, query))
  case found {
    [row] -> Ok(row)
    _ -> Error(counted("read", list.length(found), "1"))
  }
}

pub fn wrote(
  db: Db(Writing),
  expected: Int,
  query: Query(a),
) -> Result(Nil, Failure) {
  use returned <- result.try(run(db, query))
  case returned.count == expected {
    True -> Ok(Nil)
    False -> Error(counted("wrote", returned.count, int.to_string(expected)))
  }
}

pub fn each(
  db: Db(Writing),
  items: List(a),
  key: fn(a) -> String,
  query: fn(pog.Connection, a) -> Result(pog.Returned(b), pog.QueryError),
) -> Result(Nil, Failure) {
  let keyed =
    list.map(items, fn(item) { #(key(item), item) })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  let twice =
    list.window_by_2(keyed) |> list.any(fn(pair) { pair.0.0 == pair.1.0 })
  use <- bool.lazy_guard(twice, fn() { Error(odd("two writes of one key")) })
  use #(_, item) <- list.try_each(keyed)
  wrote(db, 1, query(_, item))
}

fn counted(verb: String, rows: Int, expected: String) -> Failure {
  odd(verb <> " " <> int.to_string(rows) <> " rows, expected " <> expected)
}
