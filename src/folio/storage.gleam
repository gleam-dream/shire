//// Storage declarations and the common single-value projection.

import folio
import folio/codec.{type Codec}
import folio/columns
import folio/context.{type Builder}
import folio/data
import folio/mapping
import gleam/option.{type Option}

pub fn table(
  ctx: Builder(root),
  name: String,
  key: Codec(k),
  value: Codec(v),
) -> data.Table(k, v) {
  data.table(folio.space(context.scope(ctx)), name, key, value)
}

pub fn records(
  ctx: Builder(root),
  name: String,
  key: String,
  fields: columns.Fields(v),
) -> data.Table(String, v) {
  data.records(folio.space(context.scope(ctx)), name, key, fields)
}

/// Rows grouped under a records table's key. The group column is a
/// deferred foreign key to that parent, and reading a whole group is an
/// indexed predicate both backends observe. The parent must itself be an
/// ungrouped records table of this context; `context.build` rejects
/// anything else with `InvalidParent`.
pub fn children(
  ctx: Builder(root),
  name: String,
  group: String,
  parent: data.Table(String, p),
  key: String,
  fields: columns.Fields(v),
) -> data.Groups(String, String, v) {
  data.children(
    folio.space(context.scope(ctx)),
    name,
    group,
    parent,
    key,
    fields,
  )
}

/// Guard an invariant on rows whose key is the context's root, such as the
/// root's own records row.
pub fn by_key(table: data.Table(k, v)) -> data.Guard(k) {
  data.by_key(table)
}

/// Guard an invariant on rows whose group is the context's root, such as
/// the children of the root's records row.
pub fn by_group(groups: data.Groups(g, k, v)) -> data.Guard(g) {
  data.by_group(groups)
}

pub fn define(table: data.Table(k, v)) -> data.Definition {
  data.define(table)
}

/// Declare a grouped table, such as one made by `children`.
pub fn grouped(groups: data.Groups(g, k, v)) -> data.Definition {
  data.grouped(groups)
}

pub fn value(
  table: data.Table(k, s),
  key: fn(c) -> k,
  initial: s,
) -> mapping.Rows(c, s, Nil, d) {
  mapping.rows(
    fn(cmd) { data.get(table, key(cmd)) },
    fn(row) { #(option.unwrap(data.value(row), initial), Nil) },
    fn(row, next, _) { [data.put(row, next)] },
  )
}

pub fn read(table: data.Table(k, v)) -> fn(k) -> data.Read(Option(v)) {
  data.reader(table)
}
