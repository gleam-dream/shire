//// A port is how one workflow reaches its data. `load` reads what a command
//// needs, inside the turn: the state the workflow changes, and the facts it
//// only reads. `save` writes the state that was decided. The application
//// owns its tables and queries; Folio owns the transaction.
////
//// A definition is built for one backend with its ports inside. The
//// PostgreSQL port is given the turn's own connection. The memory port is
//// given the application's own value and returns the next one; it is needed
//// only for `runtime.memory` and `simulation`.
////
//// Rules for a port's author:
////
//// 1. `load` and `save` may run several times for one turn. Do nothing in
////    them that a rollback cannot undo.
//// 2. `load` never writes.
//// 3. Never open a transaction or savepoint, `SET` a session setting,
////    `LISTEN`, or take a session lock. Use only the connection given.
//// 4. Send every query result through `rows`, `optional`, `one` or `wrote`,
////    and every integer parameter through `bigint` or `integer`. Never
////    `let assert` on one.
//// 5. Every query returns a type the driver can read. `void` cannot be read:
////    write `SELECT f()::text`.
//// 6. Name the schema in the SQL. An unqualified name resolves to the
////    context's own schema and nothing else, not even `public`.
//// 7. Any other program that writes a table a decision reads must write it
////    in a serializable transaction, or through a workflow. Where it does
////    not, read that fact with `SELECT … FOR SHARE`: the row then cannot
////    change until the turn commits.
//// 8. The state holds no value the database generates, such as a default
////    timestamp.
//// 9. A duplicate-key fault means some writer did not read that key first.
////    If both turns read the missing row, the loser is retried instead.
//// 10. Changing a column's type is never safe while nodes run.
//// 11. A command may name one row twice, such as a transfer to the same
////     account. Two writes then leave the last one. `decide` must refuse
////     such a command.
//// 12. A list in the state needs one order on both sides: `COLLATE "C"` with
////     `ORDER BY` in SQL, and a sort in `evolve`.
//// 13. Write several rows in one fixed order, such as by key. Two turns that
////     write the same rows in different orders wait for each other: transfers
////     between two accounts took about 770 ms at the 95th percentile, against
////     14 ms with the accounts in one order.
//// 14. Where a command may leave the state as it was, compare `before` with
////     `after` and skip the write. A write that changes nothing can still
////     conflict with other turns.

import folio/codec.{type Codec}
import folio/internal/port
import gleam/option.{type Option}
import pog

/// The backend, the command, the state, the facts and the change.
pub type Port(mode, command, state, facts, change) =
  port.Port(mode, command, state, facts, change)

/// The backend of a definition held in memory, over the application's value.
pub type Memory(db) =
  port.Memory(db)

/// The backend of a definition on PostgreSQL.
pub type Postgres =
  port.Postgres

/// What `save` is given: the `command`, the state `before`, the `change`,
/// and the state `after`, which `load` must find next time.
pub type Step(command, state, change) =
  port.Step(command, state, change)

/// Why a port could not load or save. The turn ends with its fault, or is
/// tried again after contention or a lost connection.
pub type Failure =
  port.Failure

pub fn memory(
  load load: fn(db, c) -> #(s, f),
  save save: fn(db, Step(c, s, d)) -> db,
) -> Port(Memory(db), c, s, f, d) {
  port.memory(load, save)
}

pub fn postgres(
  load load: fn(pog.Connection, c) -> Result(#(s, f), Failure),
  save save: fn(pog.Connection, Step(c, s, d)) -> Result(Nil, Failure),
) -> Port(Postgres, c, s, f, d) {
  port.postgres(load, save)
}

/// The port of a workflow that keeps no data, on either backend: it only
/// sends work, or its receipt is all the record it needs.
pub fn none() -> Port(mode, c, Nil, Nil, d) {
  port.none()
}

/// Keep evidence for `runtime.replay` in each receipt: the state and facts
/// as loaded, a digest of the state after, and the effects. Without it a
/// receipt stores the command, the time and the outcome, which audit and
/// deduplication need, and replay answers `InsufficientEvidence`. The
/// journal grows by the size of the state on every turn.
pub fn recorded(
  port: Port(mode, c, s, f, d),
  state state: Codec(s),
  facts facts: Codec(f),
) -> Port(mode, c, s, f, d) {
  port.recorded(port, state, facts)
}

/// Every row a query returned.
pub fn rows(
  result: Result(pog.Returned(a), pog.QueryError),
) -> Result(List(a), Failure) {
  port.rows(result)
}

/// The row of a query that finds one or none.
pub fn optional(
  result: Result(pog.Returned(a), pog.QueryError),
) -> Result(Option(a), Failure) {
  port.optional(result)
}

/// The row of a query that always finds exactly one.
pub fn one(
  result: Result(pog.Returned(a), pog.QueryError),
) -> Result(a, Failure) {
  port.one(result)
}

/// A write that must have touched exactly this many rows.
pub fn wrote(
  result: Result(pog.Returned(a), pog.QueryError),
  rows expected: Int,
) -> Result(Nil, Failure) {
  port.wrote(result, expected)
}

/// An integer for a `bigint` parameter. The driver silently wraps one that
/// does not fit in 64 bits, so pass every such parameter through this.
///
/// `save` cannot refuse, so a number that does not fit ends the turn with the
/// fault `Port`, and nothing is recorded. In memory the same number is
/// accepted. `decide` must therefore bound every number that a command brings,
/// and refuse the others.
pub fn bigint(n: Int) -> Result(Int, Failure) {
  port.bigint(n)
}

/// Like `bigint`, for an `integer` parameter, which holds 32 bits.
pub fn integer(n: Int) -> Result(Int, Failure) {
  port.integer(n)
}

/// A stored row that the port can read but not make sense of, such as a
/// status nobody knows. The turn ends with `Corrupt(reason)`, as it does for a
/// row that does not decode. Unlike a failure the other functions make, this
/// one ends the turn only if the port returns it.
pub fn unexpected(reason: String) -> Failure {
  port.unexpected(reason)
}
