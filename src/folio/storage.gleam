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

pub fn define(table: data.Table(k, v)) -> data.Definition {
  data.define(table)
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
