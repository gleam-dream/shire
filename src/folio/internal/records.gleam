//// PostgreSQL interpreter for named columns. Identifiers are validated at
//// build and quoted. Domain values always travel as bound parameters.

import folio/error.{type Fault}
import folio/internal/fields
import folio/internal/protocol as p
import folio/internal/sql.{type Tx, quoted}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import pog

pub fn layout(
  schema: p.Schema,
  name: String,
) -> Result(Option(p.Layout), Fault) {
  list.find(schema.relations, fn(r) { r.name == name })
  |> result.map(fn(r) { r.layout })
  |> result.replace_error(error.Mismatch(name))
}

fn keys(layout: p.Layout, row: p.Location) -> List(#(String, String)) {
  let item = #(quoted(layout.key), row.item)
  case layout.group {
    None -> [item]
    Some(group) -> [#(quoted(group), row.group), item]
  }
}

fn param(i: Int) -> String {
  "$" <> int.to_string(i + 1)
}

fn predicate(keys: List(#(String, String))) -> String {
  case keys {
    [] -> ""
    _ ->
      " WHERE "
      <> string.join(
        list.index_map(keys, fn(k, i) { k.0 <> "=" <> param(i) }),
        " AND ",
      )
  }
}

pub fn lookup(tx: Tx, layout: p.Layout, q: p.Query) -> Result(p.Rows, Fault) {
  let #(table, filters, suffix) = case q {
    p.Point(row, guard) -> #(row.table, keys(layout, row), case guard {
      True -> " FOR SHARE"
      False -> ""
    })
    p.Range(name, group) | p.Count(name, group) -> {
      let filters = case layout.group {
        None -> []
        Some(field) -> [#(quoted(field), group)]
      }
      #(name, filters, " ORDER BY " <> quoted(layout.key))
    }
  }
  // Keep the wire tuple separate from the physical representation.
  let fields = list.map(layout.columns, fn(c) { quoted(c.name) <> "::text" })
  let statement = case q {
    p.Count(_, _) ->
      "SELECT ''::text,count(*)::text FROM "
      <> quoted(table)
      <> predicate(filters)
    _ ->
      "SELECT "
      <> quoted(layout.key)
      <> ",array_to_json(ARRAY["
      <> string.join(fields, ",")
      <> "])::text FROM "
      <> quoted(table)
      <> predicate(filters)
      <> suffix
  }
  use rows <- result.try(sql.query(
    tx,
    statement,
    list.map(filters, fn(k) { pog.text(k.1) }),
    sql.pair(),
  ))
  case q {
    p.Count(_, _) -> Ok(rows)
    _ ->
      list.try_map(rows, fn(row) {
        use parts <- result.map(result.replace_error(
          fields.unpack(row.1),
          error.Corrupt(table),
        ))
        #(row.0, fields.pack(parts))
      })
  }
}

fn fields(
  layout: p.Layout,
  value: String,
) -> Result(List(#(p.Column, String)), Fault) {
  use parts <- result.try(result.replace_error(
    fields.unpack(value),
    error.Invalid(layout.key),
  ))
  case list.length(parts) == list.length(layout.columns) {
    True -> Ok(list.zip(layout.columns, parts))
    False -> Error(error.Invalid(layout.key))
  }
}

fn cast(field: p.Column, i: Int) -> String {
  param(i) <> "::text::" <> p.sql_type(field.kind)
}

pub fn write(tx: Tx, layout: p.Layout, edit: p.Edit) -> Result(Nil, Fault) {
  let table = quoted(edit.row.table)
  let keys = keys(layout, edit.row)
  let params = list.map(keys, fn(k) { pog.text(k.1) })
  let offset = list.length(keys)
  case edit.value {
    None ->
      sql.exec(tx, "DELETE FROM " <> table <> predicate(keys), params)
      |> result.replace(Nil)
    Some(value) -> {
      use next <- result.try(fields(layout, value))
      case edit.before {
        None -> {
          let names = list.map(keys, fn(k) { k.0 })
          let cols =
            list.append(names, list.map(next, fn(c) { quoted(c.0.name) }))
          let placeholders =
            list.append(
              list.index_map(keys, fn(_, i) { param(i) }),
              list.index_map(next, fn(c, i) { cast(c.0, i + offset) }),
            )
          let statement =
            "INSERT INTO "
            <> table
            <> "("
            <> string.join(cols, ",")
            <> ") VALUES ("
            <> string.join(placeholders, ",")
            <> ") ON CONFLICT ("
            <> string.join(names, ",")
            <> ") DO NOTHING"
          exactly_one(tx, statement, params, next)
        }
        Some(before) -> {
          use previous <- result.try(fields(layout, before))
          let changed =
            list.filter(next, fn(pair) { !list.contains(previous, pair) })
          case changed {
            [] -> Ok(Nil)
            _ -> {
              let sets =
                list.index_map(changed, fn(c, i) {
                  quoted(c.0.name) <> "=" <> cast(c.0, i + offset)
                })
              exactly_one(
                tx,
                "UPDATE "
                  <> table
                  <> " SET "
                  <> string.join(sets, ",")
                  <> predicate(keys),
                params,
                changed,
              )
            }
          }
        }
      }
    }
  }
}

fn exactly_one(
  tx: Tx,
  statement: String,
  params: List(pog.Value),
  fields: List(#(p.Column, String)),
) -> Result(Nil, Fault) {
  let args =
    list.append(params, list.map(fields, fn(pair) { pog.text(pair.1) }))
  use count <- result.try(sql.exec(tx, statement, args))
  case count {
    1 -> Ok(Nil)
    _ -> Error(error.Conflict)
  }
}
