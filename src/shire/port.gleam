//// A port is how one workflow reaches its data. `load` reads what a command
//// needs, inside the turn: the state the workflow changes, and the facts it
//// only reads. `save` writes the state that was decided. The application
//// owns its tables and queries; Shire owns the transaction.
////
//// A definition is built for one backend with its ports inside. The
//// PostgreSQL port is given a handle on the turn's transaction, `Db`, and asks
//// it one query at a time: `port.one(db, sql.member_exists(_, member))`. The
//// memory port is given the application's own value and returns the next one;
//// it is needed only for `runtime.memory` and `simulation`.
////
//// Rules for a port's author:
////
//// 1. `load` and `save` may run several times for one turn. Do nothing in
////    them that a rollback cannot undo.
//// 2. `load` never writes. Its handle has no `wrote` and no `each`, but the
////    SQL is yours, and Shire does not read it. **In production a write in
////    `load` is kept if the turn accepts.** `runtime.checked` finds it: run
////    every port under it in tests. STORAGE.md, "A write in `load`", says what
////    each of the two finds and what neither does.
//// 3. A query function runs one query on the connection it is given, and does
////    nothing else with it. The query leaves nothing on the session: no
////    `set_config` that is not local, and no session lock.
//// 4. Every query returns a type the driver can read. `void` cannot be read:
////    write `SELECT f()::text`.
//// 5. Name the schema in the SQL. An unqualified name resolves to the
////    context's own schema and nothing else, not even `public`.
//// 6. Any other program that writes a table a decision reads must write it
////    in a serializable transaction, or through a workflow. Where it does
////    not, read that fact with `SELECT … FOR SHARE` through `port.locking`: a
////    row that is there then cannot change until the turn commits. It does not
////    keep a missing row from appearing.
//// 7. The state holds no value the database generates, such as a default
////    timestamp.
//// 8. A duplicate-key fault means some writer did not read that key first.
////    If both turns read the missing row, the loser is retried instead.
//// 9. Changing a column's type is never safe while nodes run.
//// 10. A command may name one row twice, such as a transfer to the same
////     account. Two writes then leave the last one. `decide` must refuse
////     such a command.
//// 11. A list in the state needs one order on both sides: `COLLATE "C"` with
////     `ORDER BY` in SQL, and a sort in `evolve`.
//// 12. Write several rows in one fixed order. `each` does so for the rows of
////     one table; the order of the tables is yours. Two turns that write the
////     same rows in different orders wait for each other: transfers between
////     two accounts took about 770 ms at the 95th percentile, against 14 ms
////     with the accounts in one order.
//// 13. Where a command may leave the state as it was, compare `before` with
////     `after` and skip the write. A write that changes nothing can still
////     conflict with other turns.

import gleam/option.{type Option}
import pog
import shire/codec.{type Codec}
import shire/internal/port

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

/// The turn's transaction, as a port reaches it. It goes only to the functions
/// here, and only in the call of the port's function that was given it.
///
/// After the first failure they send nothing more and return that failure, so
/// the turn ends with it even if the port drops it.
pub type Db(access) =
  port.Db(access)

/// The access of `load` and of `runtime.read`: `rows`, `optional` and `one`.
pub type Reading =
  port.Reading

/// The access of `save`, which also has `wrote` and `each`.
pub type Writing =
  port.Writing

/// One query, as Squirrel generates it: a function of the connection. A
/// statement that neither reads nor writes rows, such as `COMMIT`, `SET`,
/// `SAVEPOINT` or `LOCK TABLE`, ends the turn with a `Port` fault.
pub type Query(a) =
  fn(pog.Connection) -> Result(pog.Returned(a), pog.QueryError)

pub fn memory(
  load load: fn(db, c) -> #(s, f),
  save save: fn(db, Step(c, s, d)) -> db,
) -> Port(Memory(db), c, s, f, d) {
  port.memory(load, save)
}

/// A memory port over a value that keeps a constraint, as a table does. After
/// each save `check` is given the whole value and answers with the name of the
/// constraint that it breaks. The turn then ends as it does on PostgreSQL: with
/// the refusal that `workflow.Unless` gives for that name, or with the fault
/// `Constraint(name)`.
pub fn constrained(
  port: Port(Memory(db), c, s, f, d),
  by check: fn(db) -> Result(Nil, String),
) -> Port(Memory(db), c, s, f, d) {
  port.constrained(port, check)
}

pub fn postgres(
  load load: fn(Db(Reading), c) -> Result(#(s, f), Failure),
  save save: fn(Db(Writing), Step(c, s, d)) -> Result(Nil, Failure),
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

/// The handle for a query that locks the rows it reads, such as `SELECT … FOR
/// SHARE`:
///
///     port.one(port.locking(db), sql.pinned_room(_, name))
///
/// PostgreSQL counts a lock as a write, so without this a turn that refuses ends
/// as one whose `load` wrote. Each query through this handle may count as one
/// write. So give it to that query alone, which may lock with one statement. If
/// it locks no row, a write elsewhere in `load` can take its place, and then a
/// refusal keeps that write in production. `runtime.checked` finds it.
pub fn locking(db: Db(Reading)) -> Db(Reading) {
  port.locking(db)
}

/// Every row a query returned.
pub fn rows(db: Db(access), query: Query(a)) -> Result(List(a), Failure) {
  port.rows(db, query)
}

/// The row of a query that finds one or none.
pub fn optional(db: Db(access), query: Query(a)) -> Result(Option(a), Failure) {
  port.optional(db, query)
}

/// The row of a query that always finds exactly one.
pub fn one(db: Db(access), query: Query(a)) -> Result(a, Failure) {
  port.one(db, query)
}

/// A write that must touch exactly this many rows.
///
/// `save` cannot refuse. A number that does not fit its parameter's type ends
/// the turn with the fault `Port`, before the statement is sent, and nothing is
/// recorded. In memory the same number is accepted. `decide` must therefore
/// bound every number that a command brings, and refuse the others.
pub fn wrote(
  db: Db(Writing),
  rows expected: Int,
  query query: Query(a),
) -> Result(Nil, Failure) {
  port.wrote(db, expected, query)
}

/// Write exactly one row for each item, in the byte order of the keys, which is
/// that of `COLLATE "C"`. Two items with one key end the turn before anything
/// is sent.
///
///     port.each(db, lines, key: fn(line) { line.sku }, query: fn(db, line) {
///       sql.put_line(db, order, line.sku, line.quantity)
///     })
pub fn each(
  db: Db(Writing),
  items: List(a),
  key key: fn(a) -> String,
  query query: fn(pog.Connection, a) -> Result(pog.Returned(b), pog.QueryError),
) -> Result(Nil, Failure) {
  port.each(db, items, key, query)
}

/// A stored row that the port can read but not make sense of, such as a
/// status nobody knows. The turn ends with `Corrupt("port: " <> reason)`, and
/// the caller gets the text. The quarantine says only `corrupt port`, so the text
/// may quote the row. Unlike a failure the other functions make, this
/// one ends the turn only if the port returns it.
pub fn unexpected(reason: String) -> Failure {
  port.unexpected(reason)
}
