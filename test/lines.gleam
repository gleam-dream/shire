//// A shared fixture for a state of many rows: an order's lines, loaded whole
//// and saved row by row where they changed. The order holds at most three,
//// and only reading them all keeps that: concurrent adds to one order are
//// different instances and write different rows.

import folio/codec
import folio/context
import folio/error
import folio/port.{type Memory, type Port, type Postgres, type Step}
import folio/runtime.{Accepted, Refused}
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/dynamic/decode as d
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import pog

/// Lines an order may hold.
pub const capacity = 3

/// A line's SKU and quantity.
pub type Line =
  #(String, Int)

/// SKUs to set, or to delete with `None`.
pub type Changes =
  List(#(String, Option(Int)))

pub type Edit =
  #(String, Changes)

/// An order and a SKU.
pub type Add =
  #(String, String)

pub type Ports(mode) {
  Ports(
    edit: Port(mode, Edit, List(Line), Nil, Changes),
    add: Port(mode, Add, List(Line), Nil, Changes),
  )
}

pub type Lines(mode) {
  Lines(
    definition: context.Definition(mode),
    /// Set or delete lines of an order.
    edit: Address(Edit, Int, String),
    /// Add one line, keyed by order and line.
    add: Address(Add, Int, String),
  )
}

/// The lines after the changes, in the order `load` gives them.
fn apply(lines: List(Line), changes: Changes) -> List(Line) {
  list.fold(changes, lines, fn(lines, change) {
    let others = list.filter(lines, fn(line) { line.0 != change.0 })
    case change.1 {
      None -> others
      Some(quantity) -> [#(change.0, quantity), ..others]
    }
  })
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

fn decide(
  lines: List(Line),
  changes: Changes,
) -> workflow.Decision(Int, Changes, String) {
  let skus = list.map(changes, fn(change) { change.0 })
  let after = list.length(apply(lines, changes))
  let named =
    list.all(skus, fn(sku) { sku != "" && string.code_unit_size(sku) <= 64 })
  case list.unique(skus) == skus, named {
    // Two writes of one row would leave the last one.
    False, _ -> Refuse("twice")
    _, False -> Refuse("sku")
    _, _ if after > capacity -> Refuse("full")
    _, _ -> Accept(after, changes)
  }
}

fn evidence(
  port: Port(mode, c, List(Line), Nil, Changes),
) -> Port(mode, c, List(Line), Nil, Changes) {
  port.recorded(
    port,
    state: codec.list(codec.pair(codec.text, codec.integer)),
    facts: codec.unit,
  )
}

pub fn new(ports: Ports(mode)) -> Lines(mode) {
  let ctx = context.rooted("shop", codec.text) |> context.revision(1)
  let #(ctx, edit) =
    workflow.at(
      ctx,
      "edit",
      key: fn(c: Edit) { c.0 },
      command: codec.pair(
        codec.text,
        codec.list(codec.pair(codec.text, codec.option(codec.integer))),
      ),
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, add) =
    workflow.under(
      ctx,
      "add",
      part: codec.text,
      key: fn(c) { c },
      command: codec.pair(codec.text, codec.text),
      answer: codec.integer,
      refusal: codec.text,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        edit,
        evidence(ports.edit),
        decide: fn(lines, _, c: Edit, _) { decide(lines, c.1) },
        evolve: apply,
        react: fn(_, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        add,
        evidence(ports.add),
        decide: fn(lines, _, c: Add, _) { decide(lines, [#(c.1, Some(1))]) },
        evolve: apply,
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  Lines(definition:, edit:, add:)
}

// --- memory ----------------------------------------------------------------

/// The lines of each order.
pub type Orders =
  Dict(String, List(Line))

pub fn memory() -> Ports(Memory(Orders)) {
  Ports(
    edit: remembered(fn(c: Edit) { c.0 }),
    add: remembered(fn(c: Add) { c.0 }),
  )
}

fn remembered(
  order: fn(c) -> String,
) -> Port(Memory(Orders), c, List(Line), Nil, Changes) {
  port.memory(
    load: fn(orders, c) {
      #(dict.get(orders, order(c)) |> result.unwrap([]), Nil)
    },
    save: fn(orders, s) { dict.insert(orders, order(s.command), s.after) },
  )
}

// --- PostgreSQL ------------------------------------------------------------

pub const tables = [
  "CREATE TABLE shop.lines (
    order_id text NOT NULL, sku text COLLATE \"C\" NOT NULL,
    quantity bigint NOT NULL, PRIMARY KEY (order_id, sku))",
]

pub fn postgres() -> Ports(Postgres) {
  Ports(edit: stored(fn(c: Edit) { c.0 }), add: stored(fn(c: Add) { c.0 }))
}

fn stored(
  order: fn(c) -> String,
) -> Port(Postgres, c, List(Line), Nil, Changes) {
  port.postgres(
    load: fn(db, c) {
      use lines <- result.map(port.rows(select(db, order(c))))
      #(lines, Nil)
    },
    // Only the rows that differ, in the order of their SKUs.
    save: fn(db, s: Step(c, List(Line), Changes)) {
      let order = order(s.command)
      let changes = list.sort(s.change, fn(a, b) { string.compare(a.0, b.0) })
      use #(sku, quantity) <- list.try_each(changes)
      let before = list.key_find(s.before, sku) |> option.from_result
      case quantity {
        _ if quantity == before -> Ok(Nil)
        Some(quantity) -> {
          use quantity <- result.try(port.bigint(quantity))
          pog.query(
            "INSERT INTO shop.lines (order_id, sku, quantity) VALUES ($1, $2, $3) ON CONFLICT (order_id, sku) DO UPDATE SET quantity = excluded.quantity",
          )
          |> pog.parameter(pog.text(order))
          |> pog.parameter(pog.text(sku))
          |> pog.parameter(pog.int(quantity))
          |> pog.execute(db)
          |> port.wrote(rows: 1)
        }
        None ->
          pog.query("DELETE FROM shop.lines WHERE order_id = $1 AND sku = $2")
          |> pog.parameter(pog.text(order))
          |> pog.parameter(pog.text(sku))
          |> pog.execute(db)
          |> port.wrote(rows: 1)
      }
    },
  )
}

/// An order's lines, in the order `apply` keeps.
pub fn select(
  db: pog.Connection,
  order: String,
) -> Result(pog.Returned(Line), pog.QueryError) {
  pog.query(
    "SELECT sku, quantity FROM shop.lines WHERE order_id = $1 ORDER BY sku",
  )
  |> pog.parameter(pog.text(order))
  |> pog.returning({
    use sku <- d.field(0, d.string)
    use quantity <- d.field(1, d.int)
    d.success(#(sku, quantity))
  })
  |> pog.execute(db)
}

// --- one scenario for both -------------------------------------------------

/// Create lines, then change some, add one, delete one and leave one
/// untouched, then the refusals. `lines` reads what the store's backend
/// holds of the order.
pub fn scenario(
  start: runtime.Store(m),
  app: Lines(m),
  lines: fn(runtime.Store(m)) -> List(Line),
) -> runtime.Store(m) {
  let s = runtime.checked(start)
  // Not the order of an alphabet: capitals come first and é last.
  let assert Ok(#(s, Accepted(3))) =
    runtime.submit(
      s,
      "create",
      app.edit,
      #("o", [#("é", Some(1)), #("b", Some(2)), #("C", Some(3))]),
    )
  let assert [#("C", 3), #("b", 2), #("é", 1)] = lines(s)
  let assert Ok(#(s, Accepted(3))) =
    runtime.submit(
      s,
      "change",
      app.edit,
      #("o", [#("é", Some(1)), #("b", Some(5)), #("C", None), #("d", Some(4))]),
    )
  let after = [#("b", 5), #("d", 4), #("é", 1)]
  let assert True = lines(s) == after
  let assert Ok(#(s, Refused("full"))) =
    runtime.submit(s, "over", app.add, #("o", "e"))
  // A SKU named twice is refused, even when one change repeats the loaded
  // value or deletes the row; so is one the table cannot hold.
  let s =
    [
      #("twice", "twice-1", [#("b", Some(6)), #("b", Some(7))]),
      #("twice", "twice-2", [#("b", Some(5)), #("b", Some(6))]),
      #("twice", "twice-3", [#("b", Some(6)), #("b", None)]),
      #("sku", "long", [#("d", None), #(string.repeat("k", 65), Some(1))]),
    ]
    |> list.fold(s, fn(s, case_) {
      let #(reason, id, changes) = case_
      let assert Ok(#(s, Refused(found))) =
        runtime.submit(s, id, app.edit, #("o", changes))
      let assert True = found == reason as id
      s
    })
  // PostgreSQL stores no NUL in a text and memory would, so a command that
  // holds one is refused before its turn, however deep it is.
  let assert Error(error.Invalid(_)) =
    runtime.submit(
      s,
      "nul",
      app.edit,
      #("o", [#("b", None), #("x\u{0000}", Some(1))]),
    )
  let assert Ok(None) = runtime.audit(s, "nul")
  let assert True = lines(s) == after
  list.each(recorded, fn(id) {
    let assert Ok(runtime.Reproduced) = runtime.replay(s, id) as id
  })
  s
}

pub const recorded = [
  "create", "change", "over", "twice-1", "twice-2", "twice-3", "long",
]
