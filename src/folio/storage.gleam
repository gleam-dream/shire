//// Storage declarations and the common single-value projection. Declaring
//// a table registers it: each declaration returns the builder it was
//// declared on, with the table added, and the table.

import folio/codec.{type Codec}
import folio/columns
import folio/context.{type Builder}
import folio/internal/engine
import folio/internal/rows
import gleam/option.{type Option}

pub fn table(
  builder: Builder(root),
  name: String,
  key: Codec(k),
  value: Codec(v),
) -> #(Builder(root), rows.Table(k, v)) {
  let table = rows.table(engine.space(builder), name, key, value)
  #(engine.declare(builder, rows.define(table)), table)
}

pub fn records(
  builder: Builder(root),
  name: String,
  key: String,
  fields: columns.Fields(v),
) -> #(Builder(root), rows.Table(String, v)) {
  let table = rows.records(engine.space(builder), name, key, fields)
  #(engine.declare(builder, rows.define(table)), table)
}

/// Rows grouped under a records table's key. The group column is a
/// deferred foreign key to that parent, and reading a whole group is an
/// indexed predicate both backends observe. The parent must itself be an
/// ungrouped records table of this context; `context.build` rejects
/// anything else with `InvalidParent`.
pub fn children(
  builder: Builder(root),
  name: String,
  group: String,
  parent: rows.Table(String, p),
  key: String,
  fields: columns.Fields(v),
) -> #(Builder(root), rows.Groups(String, String, v)) {
  let groups =
    rows.children(engine.space(builder), name, group, parent, key, fields)
  #(engine.declare(builder, rows.grouped(groups)), groups)
}

/// A table whose key is in two parts, a group and a key within it. A group
/// is an indexed range: `data.within` reads or writes one.
pub fn groups(
  builder: Builder(root),
  name: String,
  group: Codec(g),
  key: Codec(k),
  value: Codec(v),
) -> #(Builder(root), rows.Groups(g, k, v)) {
  let groups = rows.groups(engine.space(builder), name, group, key, value)
  #(engine.declare(builder, rows.grouped(groups)), groups)
}

/// A table whose value must name a key of the parent table. The parent must
/// be an ungrouped key-value table of this context. Its key codec is
/// inherited rather than supplied again.
pub fn references(
  builder: Builder(root),
  name: String,
  key: Codec(k),
  parent: rows.Table(v, t),
) -> #(Builder(root), rows.Table(k, v)) {
  let table = rows.references(engine.space(builder), name, key, parent)
  #(engine.declare(builder, rows.define(table)), table)
}

/// Guard an invariant on rows whose key is the context's root, such as the
/// root's own records row.
pub fn by_key(table: rows.Table(k, v)) -> rows.Guard(k) {
  rows.by_key(table)
}

/// Guard an invariant on rows whose group is the context's root, such as
/// the children of the root's records row.
pub fn by_group(groups: rows.Groups(g, k, v)) -> rows.Guard(g) {
  rows.by_group(groups)
}

pub fn value(
  table: rows.Table(k, s),
  key: fn(c) -> k,
  initial: s,
) -> rows.Mapping(c, s, Nil, d) {
  rows.mapping(
    fn(cmd) { rows.get(table, key(cmd)) },
    fn(row) { #(option.unwrap(rows.value(row), initial), Nil) },
    fn(row, next, _) { [rows.put(row, next)] },
  )
}

pub fn read(table: rows.Table(k, v)) -> fn(k) -> rows.Read(Option(v)) {
  rows.reader(table)
}
