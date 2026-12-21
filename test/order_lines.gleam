//// A shared fixture for writable child sets: orders with a line capacity,
//// lines grouped under their order, and workflows that read the whole
//// group with write authority and write back only what changed. Used by
//// the memory tests and by `postgres_check`.

import folio
import folio/codec
import folio/columns
import folio/context
import folio/data
import folio/error
import folio/mapping
import folio/runtime
import folio/storage
import folio/workflow.{type Address}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// Lines an order may hold.
pub const capacity = 3

pub type Lines {
  Lines(
    definition: context.Definition,
    /// Set or delete (`None`) lines of an order, creating the order.
    edit: Address(#(String, List(#(String, Option(Int)))), Int, String),
    /// Add one line, keyed by order and line: concurrent adds to one order
    /// are different instances, and only the group read keeps the capacity.
    add: Address(#(String, String), Int, String),
    lines: data.Groups(String, String, Int),
  )
}

fn apply(
  rows: List(#(String, Int)),
  changes: List(#(String, Option(Int))),
) -> List(#(String, Int)) {
  list.fold(changes, rows, fn(rows, change) {
    let others = list.filter(rows, fn(row) { row.0 != change.0 })
    case change.1 {
      None -> others
      Some(quantity) -> [#(change.0, quantity), ..others]
    }
  })
}

fn decide(rows, changes) -> folio.Decision(_, Int, String) {
  let after = apply(rows, changes)
  case list.length(after) > capacity {
    True -> folio.Refuse("full")
    False -> folio.Accept(list.length(after), changes)
  }
}

fn save(
  bundle: #(data.Cell(Int), data.Cells(String, Int)),
  changes: List(#(String, Option(Int))),
) -> List(data.Write) {
  let #(order, lines) = bundle
  let set =
    list.filter_map(changes, fn(c) {
      case c.1 {
        Some(quantity) -> Ok(#(c.0, quantity))
        None -> Error(Nil)
      }
    })
  let deleted =
    list.filter_map(changes, fn(c) {
      case c.1 {
        None -> Ok(data.delete(lines, c.0))
        Some(_) -> Error(Nil)
      }
    })
  [data.put(order, capacity), ..list.append(data.upsert(lines, set), deleted)]
}

pub fn new(name: String) -> Result(Lines, folio.Problem) {
  let ctx = context.rooted(name, codec.text)
  let orders =
    storage.records(ctx, "orders", "order_id", columns.integer("cap"))
  let lines =
    storage.children(
      ctx,
      "lines",
      "order_id",
      orders,
      "sku",
      columns.integer("quantity"),
    )
  let edit =
    workflow.at(
      ctx,
      "edit",
      fn(c: #(String, List(#(String, Option(Int))))) { c.0 },
      codec.pair(
        codec.text,
        codec.list(codec.pair(codec.text, codec.option(codec.integer))),
      ),
      codec.integer,
      codec.text,
    )
  let add =
    workflow.under(
      ctx,
      "add",
      codec.text,
      fn(c) { c },
      codec.pair(codec.text, codec.text),
      codec.integer,
      codec.text,
    )
  let load = fn(order: String) {
    use cell <- data.read(data.get(orders, order))
    use group <- data.read(data.cells(data.within(lines, order)))
    data.yield(#(cell, group))
  }
  let builder =
    ctx
    |> context.storage([storage.define(orders), storage.grouped(lines)])
    |> context.workflow(
      workflow.define(
        edit,
        mapping.rows(
          load: fn(c: #(String, List(#(String, Option(Int))))) { load(c.0) },
          project: fn(b: #(data.Cell(Int), data.Cells(String, Int))) {
            #(data.entries(b.1), Nil)
          },
          save: fn(b, _, changes) { save(b, changes) },
        ),
        decide: fn(rows, _, c: #(String, List(#(String, Option(Int)))), _) {
          decide(rows, c.1)
        },
        evolve: apply,
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        add,
        mapping.rows(
          load: fn(c: #(String, String)) { load(c.0) },
          project: fn(b: #(data.Cell(Int), data.Cells(String, Int))) {
            #(data.entries(b.1), Nil)
          },
          save: fn(b, _, changes) { save(b, changes) },
        ),
        decide: fn(rows, _, c: #(String, String), _) {
          decide(rows, [#(c.1, Some(1))])
        },
        evolve: apply,
        react: fn(_, _, _) { [] },
      ),
    )
  case context.build(builder) {
    Error(problem) -> Error(problem)
    Ok(definition) -> Ok(Lines(definition:, edit:, add:, lines:))
  }
}

/// The same turns on any store: create lines, then change some, add one,
/// delete one and leave one untouched, then the refusals no store may
/// commit. Returns the store after the last committed turn.
pub fn scenario(s: runtime.Store(m), app: Lines) -> runtime.Store(m) {
  let assert Ok(#(s, folio.Accepted(3))) =
    runtime.submit(
      s,
      "create",
      0,
      app.edit,
      #("o", [
        #("a", Some(1)),
        #("b", Some(2)),
        #("c", Some(3)),
      ]),
    )
  let assert Ok(#(s, folio.Accepted(3))) =
    runtime.submit(
      s,
      "change",
      1,
      app.edit,
      #("o", [
        #("a", Some(1)),
        #("b", Some(5)),
        #("c", None),
        #("d", Some(4)),
      ]),
    )
  let assert Ok([#("a", 1), #("b", 5), #("d", 4)]) =
    runtime.inspect(s, data.all(data.within(app.lines, "o")))
  let assert Ok(#(s, folio.Refused("full"))) =
    runtime.submit(s, "over", 2, app.add, #("o", "e"))
  // A key written twice is refused, even when one write repeats the
  // loaded value or deletes the row.
  let twice = fn(changes) {
    runtime.submit(s, "twice", 3, app.edit, #("o", changes))
  }
  let assert Error(error.DuplicateWrite("lines")) =
    twice([#("b", Some(6)), #("b", Some(7))])
  let assert Error(error.DuplicateWrite("lines")) =
    twice([#("b", Some(5)), #("b", Some(6))])
  let assert Error(error.DuplicateWrite("lines")) =
    twice([#("b", Some(6)), #("b", None)])
  // A key its codec or the key bound refuses is invalid, not written.
  let assert Error(error.Invalid("lines")) =
    twice([#("d", None), #("x\u{0000}", Some(1))])
  let assert Error(error.Invalid("lines")) =
    twice([#("d", None), #(string.repeat("k", 513), Some(1))])
  let assert Ok(option.None) = folio.audit(s, "twice")
  s
}

pub const audited = ["create", "change", "over"]
