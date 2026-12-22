//// A context is declared on a builder, then sealed by `build`. Each
//// declaration (`workflow.at`, `workflow.outlet`, …) returns the builder with
//// the declaration registered beside what it declared, so its result is not
//// an address until that pair is taken apart. Binding the returned builder to
//// `_` still compiles: `build` then rejects a workflow declared on the
//// dropped builder. Opening a store only accepts a sealed definition.

import folio/codec.{type Codec}
import folio/internal/engine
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
  /// A workflow whose address was declared on another builder: another
  /// context, or a builder value this one was not derived from.
  ForeignDeclaration(String)
  Empty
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
/// beside the new. Each receipt records it, and replay
/// compares a receipt only at its own revision.
pub fn revision(builder: Builder(r, mode), revision: Int) -> Builder(r, mode) {
  engine.revision(builder, revision)
}

/// The version of the rules within a revision, 0 unless set. Raise it when
/// `decide`, `evolve` or `react` comes to another result and old nodes may
/// still decide by the old rule until they stop. If they may not, raise the
/// revision instead. Each receipt keeps the number, and `runtime.replay` and
/// `runtime.compare` decide a turn again only under its own.
pub fn rules(builder: Builder(r, mode), rules: Int) -> Builder(r, mode) {
  engine.rules(builder, rules)
}

pub fn build(builder: Builder(r, mode)) -> Result(Definition(mode), Problem) {
  engine.build(builder) |> result.map_error(problem)
}

fn problem(rejection: engine.Rejection) -> Problem {
  case rejection {
    engine.Duplicate(name) -> Duplicate(name)
    engine.InvalidName(name) -> InvalidName(name)
    engine.ForeignDeclaration(name) -> ForeignDeclaration(name)
    engine.Empty -> Empty
    engine.Undefined(name) -> Undefined(name)
  }
}
