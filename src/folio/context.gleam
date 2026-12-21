//// Assemble declarations first. Opening a store only accepts a sealed definition.

import folio
import folio/codec.{type Codec}
import folio/data
import gleam/list

pub opaque type Builder(root) {
  Builder(
    scope: folio.Context(root),
    tables: List(data.Definition),
    workflows: List(folio.Member),
    invariants: List(folio.Invariant),
  )
}

pub type Definition =
  folio.Program

pub fn new(name: String) -> Builder(folio.Independent) {
  Builder(folio.rootless(name), [], [], [])
}

pub fn rooted(name: String, key: Codec(k)) -> Builder(folio.Root(k)) {
  Builder(folio.rooted(name, key), [], [], [])
}

@internal
pub fn scope(builder: Builder(r)) -> folio.Context(r) {
  builder.scope
}

pub fn storage(
  builder: Builder(r),
  tables: List(data.Definition),
) -> Builder(r) {
  Builder(..builder, tables: list.append(builder.tables, tables))
}

pub fn workflow(builder: Builder(r), workflow: folio.Member) -> Builder(r) {
  Builder(..builder, workflows: [workflow, ..builder.workflows])
}

/// Declare a rule over shared rows once. After any turn whose edits touch a
/// guarded row, and before it commits, the runtime reads `over` for that
/// row's root on the turn's own post-write state and checks `holds`. A
/// failure is a durable `folio.InvariantViolation(name)`: the turn's domain
/// edits and effects are discarded and its incoming work is consumed.
/// `over` and `holds` must be pure. A table left out of `guards` is not
/// checked; `build` rejects guards on undeclared tables or in another
/// format than the root.
pub fn invariant(
  builder: Builder(folio.Root(k)),
  name name: String,
  over over: fn(k) -> data.Read(a),
  holds holds: fn(a) -> Bool,
  guards guards: List(data.Guard(k)),
) -> Builder(folio.Root(k)) {
  let rule = folio.invariant(builder.scope, name, over, holds, guards)
  Builder(..builder, invariants: [rule, ..builder.invariants])
}

pub fn build(builder: Builder(r)) -> Result(Definition, folio.Problem) {
  folio.assemble(
    builder.scope,
    builder.tables,
    list.reverse(builder.workflows),
    list.reverse(builder.invariants),
  )
}

pub fn outlet(builder: Builder(r), destination: folio.Outlet(c)) -> Builder(r) {
  workflow(builder, folio.route(destination))
}
