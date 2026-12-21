//// A context is declared on a builder, then sealed by `build`. Each
//// declaration (`storage.table`, `workflow.at`, `workflow.outlet`, …)
//// returns the builder with the declaration registered beside what it
//// declared, so a declaration's result is not a table or an address until
//// that pair is taken apart. Binding the returned builder to `_` still
//// compiles: `build` then rejects a workflow, parent or guard declared on
//// the dropped builder, and a turn or read that reaches a table declared on
//// it fails with `Mismatch`. Opening a store only accepts a sealed
//// definition.

import folio/codec.{type Codec}
import folio/internal/engine
import folio/internal/rows
import gleam/result

/// Declarations of one context, before `build` seals them.
pub type Builder(root, mode) =
  engine.Builder(root, mode)

/// A sealed context for one backend: what a store opens. `mode` is
/// `port.Postgres` or `port.Memory(db)`, as its workflows' ports say.
pub type Definition(mode) =
  engine.Program(mode)

/// The root of a rooted context: every address declared with `workflow.at`
/// or `workflow.under` is keyed by it.
pub type Root(k) =
  engine.Root(k)

/// A context without a root: its addresses are declared with
/// `workflow.apart`.
pub type Rootless =
  engine.Rootless

/// Why `build` refused the declarations.
pub type Problem {
  Duplicate(String)
  InvalidName(String)
  /// A workflow, or a table, declared on another builder: another context,
  /// or a builder value this one was not derived from.
  ForeignDeclaration(String)
  /// A child table whose parent is not a declared, ungrouped records table
  /// (or, for a reference, a declared single-key table) of this context.
  InvalidParent(String)
  Empty
  /// An invariant without guards would never be checked.
  Unguarded(invariant: String)
  /// An invariant guards a table this context does not declare.
  UndeclaredGuard(invariant: String, table: String)
  /// The guarded key or group is stored in another format than the root.
  GuardFormat(invariant: String, table: String)
  /// An address declared on this context with no workflow defined for it.
  Undefined(String)
}

pub fn new(name: String) -> Builder(Rootless, mode) {
  engine.new(name)
}

pub fn rooted(name: String, key: Codec(k)) -> Builder(Root(k), mode) {
  engine.rooted(name, key)
}

/// Register the workflow defined for one of this context's addresses.
/// `build` rejects an address without one.
pub fn workflow(
  builder: Builder(r, mode),
  workflow: engine.Member(mode),
) -> Builder(r, mode) {
  engine.register(builder, workflow)
}

/// The release of the context's tables and rules this definition is written
/// for, 0 unless set. `runtime.open` and every later transaction of the store
/// refuse with `SchemaChanged` unless the database is at the same one, which
/// the release's migration names. Raise it when the old code must not write
/// beside the new. Each receipt of a written port records it, and replay
/// compares a receipt only at its own revision.
pub fn revision(builder: Builder(r, mode), revision: Int) -> Builder(r, mode) {
  engine.revision(builder, revision)
}

/// Declare a rule over shared rows once. After any turn whose edits touch a
/// guarded row, and before it commits, the runtime reads `over` for that
/// row's root on the turn's own post-write state and checks `holds`. A
/// failure is a durable `runtime.InvariantViolation(name)`: the turn's
/// domain edits and effects are discarded and its incoming work is
/// consumed. `over` and `holds` must be pure. A table left out of `guards`
/// is not checked; `build` rejects guards on undeclared tables or in
/// another format than the root. Only table mappings edit guarded rows: a
/// written port's turn checks no invariant.
pub fn invariant(
  builder: Builder(Root(k), mode),
  name name: String,
  over over: fn(k) -> rows.Read(a),
  holds holds: fn(a) -> Bool,
  guards guards: List(rows.Guard(k)),
) -> Builder(Root(k), mode) {
  engine.invariant(builder, name, over, holds, guards)
}

pub fn build(builder: Builder(r, mode)) -> Result(Definition(mode), Problem) {
  engine.build(builder) |> result.map_error(problem)
}

fn problem(rejection: engine.Rejection) -> Problem {
  case rejection {
    engine.Duplicate(name) -> Duplicate(name)
    engine.InvalidName(name) -> InvalidName(name)
    engine.ForeignDeclaration(name) -> ForeignDeclaration(name)
    engine.InvalidParent(name) -> InvalidParent(name)
    engine.Empty -> Empty
    engine.Unguarded(name) -> Unguarded(name)
    engine.UndeclaredGuard(name, table) -> UndeclaredGuard(name, table)
    engine.GuardFormat(name, table) -> GuardFormat(name, table)
    engine.Undefined(name) -> Undefined(name)
  }
}
