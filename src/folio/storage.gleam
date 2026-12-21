//// Temporary: table declarations and mappings that Folio reads and writes
//// itself. `value`, `rows` and `document` each make a port for either
//// backend, so a definition can hold mapped workflows beside ones with a
//// written `folio/port` while they are converted. This module, `folio/data`
//// and `folio/columns` leave when none is mapped.
////
//// Declaring a table registers it: each declaration returns the builder it
//// was declared on, with the table added, and the table.

import folio/codec.{type Codec}
import folio/columns
import folio/context.{type Builder}
import folio/internal/engine
import folio/internal/port
import folio/internal/rows
import folio/port.{type Port} as _
import gleam/option

/// A declared table, or one group of one. `kind` is `Whole(Keyed)`,
/// `Whole(Record)` or `Slice`, so a group cannot be passed where a whole
/// table is required, nor a key-value table where a records table is.
pub type Table(kind, k, v) =
  rows.Table(kind, k, v)

/// Every row of a declared table.
pub type Whole(shape) =
  rows.Whole(shape)

/// A whole table with a unique key and a codec value, declared with
/// `table` or `references`.
pub type Keyed =
  rows.Keyed

/// A whole table with a named text key and typed columns, declared with
/// `records`.
pub type Record =
  rows.Record

/// One group of a grouped table, selected with `data.within`.
pub type Slice =
  rows.Slice

/// A grouped table, declared with `groups` or `children`. `data.within`
/// selects one group.
pub type Groups(g, k, v) =
  rows.Groups(g, k, v)

/// Rows an invariant constrains, made by `by_key` or `by_group`.
pub type Guard(root) =
  rows.Guard(root)

pub fn table(
  builder: Builder(root, mode),
  name: String,
  key: Codec(k),
  value: Codec(v),
) -> #(Builder(root, mode), Table(Whole(Keyed), k, v)) {
  let table = rows.table(engine.space(builder), name, key, value)
  #(engine.declare(builder, rows.define(table)), table)
}

pub fn records(
  builder: Builder(root, mode),
  name: String,
  key_column key: String,
  fields fields: columns.Fields(v),
) -> #(Builder(root, mode), Table(Whole(Record), String, v)) {
  let table = rows.records(engine.space(builder), name, key, fields)
  #(engine.declare(builder, rows.define(table)), table)
}

/// Rows grouped under a records table's key. The group column is a
/// deferred foreign key to that parent, and reading a whole group is an
/// indexed predicate both backends observe. The parent's type makes it a
/// whole records table; `context.build` rejects one declared on another
/// builder with `InvalidParent`.
pub fn children(
  builder: Builder(root, mode),
  name: String,
  parent parent: Table(Whole(Record), String, p),
  group_column group: String,
  key_column key: String,
  fields fields: columns.Fields(v),
) -> #(Builder(root, mode), Groups(String, String, v)) {
  let groups =
    rows.children(engine.space(builder), name, group, parent, key, fields)
  #(engine.declare(builder, rows.grouped(groups)), groups)
}

/// A table whose key is in two parts, a group and a key within it. A group
/// is an indexed range: `data.within` reads or writes one.
pub fn groups(
  builder: Builder(root, mode),
  name: String,
  group: Codec(g),
  key: Codec(k),
  value: Codec(v),
) -> #(Builder(root, mode), Groups(g, k, v)) {
  let groups = rows.groups(engine.space(builder), name, group, key, value)
  #(engine.declare(builder, rows.grouped(groups)), groups)
}

/// A table whose value must name a key of the parent table, a whole
/// key-value table of this context. Its key codec is inherited rather than
/// supplied again.
pub fn references(
  builder: Builder(root, mode),
  name: String,
  key: Codec(k),
  parent: Table(Whole(Keyed), v, t),
) -> #(Builder(root, mode), Table(Whole(Keyed), k, v)) {
  let table = rows.references(engine.space(builder), name, key, parent)
  #(engine.declare(builder, rows.define(table)), table)
}

/// Guard an invariant on rows whose key is the context's root, such as the
/// root's own records row.
pub fn by_key(table: Table(Whole(shape), k, v)) -> Guard(k) {
  rows.by_key(table)
}

/// Guard an invariant on rows whose group is the context's root, such as
/// the children of the root's records row.
pub fn by_group(groups: Groups(g, k, v)) -> Guard(g) {
  rows.by_group(groups)
}

/// One value per key: the decision's state is the table's value at the
/// command's key, `initial` when absent, and an accepted or owed decision
/// writes the evolved state back.
pub fn value(
  table: Table(kind, k, s),
  key: fn(c) -> k,
  initial: s,
) -> Port(mode, c, s, Nil, d) {
  rows.mapping(
    fn(cmd) { rows.get(table, key(cmd)) },
    fn(row) { #(option.unwrap(rows.value(row), initial), Nil) },
    fn(row, next, _) { [rows.put(row, next)] },
  )
  |> port.mapped
}

/// Reconstruct a decision's state from any bundle of reads. `save`
/// receives the bundle read in this attempt, the evolved state and the
/// change, and returns the writes.
pub fn rows(
  load load: fn(c) -> rows.Read(bundle),
  project project: fn(bundle) -> #(s, f),
  save save: fn(bundle, s, d) -> List(rows.Write),
) -> Port(mode, c, s, f, d) {
  rows.mapping(load, project, save)
  |> port.mapped
}

/// Store one aggregate as a single keyed document. Its table supplies the
/// codec; a missing document starts at `initial`. `project` derives the
/// decision's state and facts from the document and the command, and
/// `save` the next document from the evolved state and change. Only an
/// accepted or owed decision saves, and a save replaces the whole document.
pub fn document(
  table: Table(kind, k, doc),
  key key: fn(c) -> k,
  initial initial: doc,
  project project: fn(doc, c) -> #(s, f),
  save save: fn(doc, c, s, d) -> doc,
) -> Port(mode, c, s, f, d) {
  rows.mapping(
    fn(cmd) {
      use cell <- rows.map(rows.get(table, key(cmd)))
      #(cmd, cell, option.unwrap(rows.value(cell), initial))
    },
    fn(bundle) { project(bundle.2, bundle.0) },
    fn(bundle, next, change) {
      let #(cmd, cell, doc) = bundle
      [rows.put(cell, save(doc, cmd, next, change))]
    },
  )
  |> port.mapped
}
