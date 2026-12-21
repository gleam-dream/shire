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
  )
}

pub type Definition =
  folio.Program

pub fn new(name: String) -> Builder(folio.Independent) {
  Builder(folio.rootless(name), [], [])
}

pub fn rooted(name: String, key: Codec(k)) -> Builder(folio.Root(k)) {
  Builder(folio.rooted(name, key), [], [])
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

pub fn build(builder: Builder(r)) -> Result(Definition, folio.Problem) {
  folio.build(builder.scope, builder.tables, list.reverse(builder.workflows))
}

pub fn outlet(builder: Builder(r), destination: folio.Outlet(c)) -> Builder(r) {
  workflow(builder, folio.route(destination))
}
