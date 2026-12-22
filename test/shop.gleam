//// A shop that announces its orders, and contexts that hear of them. Each
//// listener counts how often an order had its effect. `event_test` runs them in
//// memory, `event_check` on PostgreSQL.

import folio/codec.{type Codec}
import folio/context
import folio/event.{type Event}
import folio/link.{type Link}
import folio/port.{type Memory, type Port, type Postgres}
import folio/workflow.{type Address, type Effect, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/dynamic/decode as d
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import pog

pub type Order {
  Order(id: String, total: Int)
}

pub fn order() -> Codec(Order) {
  codec.map(
    codec.pair(codec.text, codec.integer),
    format: "order",
    into: fn(order: Order) { #(order.id, order.total) },
    from: fn(pair) { Ok(Order(pair.0, pair.1)) },
  )
}

pub type Shop(mode) {
  Shop(
    definition: context.Definition(mode),
    place: Address(Order, Nil, String),
    placed: Event(Order),
  )
}

/// An order is placed once, and announced in the turn that places it.
pub fn shop(orders: Port(mode, Order, Option(Int), Nil, Order)) -> Shop(mode) {
  at(orders, revision: 1)
}

pub fn at(
  orders: Port(mode, Order, Option(Int), Nil, Order),
  revision revision: Int,
) -> Shop(mode) {
  let ctx = context.new("shop") |> context.revision(revision)
  let #(ctx, placed) =
    event.declare(
      ctx,
      "order_placed",
      key: fn(order: Order) { order.id },
      command: order(),
    )
  let #(definition, place) =
    placing(ctx, orders, fn(order) { [event.announce(placed, order)] })
  Shop(definition:, place:, placed:)
}

/// The shop without the event.
pub fn silent(
  orders: Port(mode, Order, Option(Int), Nil, Order),
) -> context.Definition(mode) {
  let ctx = context.new("shop") |> context.revision(1)
  placing(ctx, orders, fn(_) { [] }).0
}

fn placing(
  ctx,
  orders: Port(mode, Order, Option(Int), Nil, Order),
  react: fn(Order) -> List(Effect(Order)),
) -> #(context.Definition(mode), Address(Order, Nil, String)) {
  let #(ctx, place) =
    workflow.apart(
      ctx,
      "place",
      identity: codec.text,
      key: fn(order: Order) { order.id },
      command: order(),
      answer: codec.unit,
      refusal: codec.text,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        place,
        orders,
        decide: fn(before, _, order, _) {
          case before {
            None -> Accept(Nil, order)
            Some(_) -> Refuse("placed before")
          }
        },
        evolve: fn(_, order: Order) { Some(order.total) },
        react: fn(step, _) { react(step.change) },
      ),
    )
    |> context.build
  #(definition, place)
}

pub type Listener(mode) {
  Listener(
    definition: context.Definition(mode),
    hear: Address(Order, Int, String),
  )
}

/// It refuses an order of a negative total, and raises on 13.
pub fn listener(
  name: String,
  heard: Port(mode, Order, Int, Nil, Order),
) -> Listener(mode) {
  let ctx = context.new(name) |> context.revision(1)
  let #(ctx, hear) =
    workflow.apart(
      ctx,
      "hear",
      identity: codec.text,
      key: fn(order: Order) { order.id },
      command: order(),
      answer: codec.integer,
      refusal: codec.text,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        hear,
        heard,
        decide: fn(times, _, order: Order, _) {
          case order.total {
            13 if name == "shipping" -> panic as "thirteen"
            n if n < 0 -> Refuse("negative")
            _ -> Accept(times + 1, order)
          }
        },
        evolve: fn(times, _) { times + 1 },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  Listener(definition:, hear:)
}

pub fn heard_by(shop: Shop(m), name: String, listener: Listener(n)) -> Link {
  event.subscribe(shop.placed, name, to: listener.hear, command: fn(o) { o })
}

// --- memory ----------------------------------------------------------------

pub type Book =
  Dict(String, Int)

pub fn orders_memory() -> Port(Memory(Book), Order, Option(Int), Nil, Order) {
  port.memory(
    load: fn(book, order: Order) {
      #(dict.get(book, order.id) |> option.from_result, Nil)
    },
    save: fn(book, step: port.Step(Order, Option(Int), Order)) {
      dict.insert(book, step.change.id, step.change.total)
    },
  )
}

pub fn heard_memory() -> Port(Memory(Book), Order, Int, Nil, Order) {
  port.memory(
    load: fn(book, order: Order) {
      #(dict.get(book, order.id) |> result.unwrap(0), Nil)
    },
    save: fn(book, step: port.Step(Order, Int, Order)) {
      dict.insert(book, step.change.id, step.after)
    },
  )
}

// --- PostgreSQL ------------------------------------------------------------

pub const orders_table =
  "CREATE TABLE shop.orders (id text COLLATE \"C\" PRIMARY KEY, total bigint NOT NULL)"

pub fn heard_table(name: String) -> String {
  "CREATE TABLE "
  <> name
  <> ".heard (id text COLLATE \"C\" PRIMARY KEY, times bigint NOT NULL, total bigint NOT NULL)"
}

pub fn orders_postgres() -> Port(Postgres, Order, Option(Int), Nil, Order) {
  port.postgres(
    load: fn(db, order: Order) {
      port.optional(db, fn(conn) {
        pog.query("SELECT total FROM orders WHERE id = $1::text")
        |> pog.parameter(pog.text(order.id))
        |> pog.returning(d.at([0], d.int))
        |> pog.execute(conn)
      })
      |> result.map(fn(total) { #(total, Nil) })
    },
    save: fn(db, step: port.Step(Order, Option(Int), Order)) {
      port.wrote(db, rows: 1, query: fn(conn) {
        pog.query("INSERT INTO orders VALUES ($1, $2)")
        |> pog.parameter(pog.text(step.change.id))
        |> pog.parameter(pog.int(step.change.total))
        |> pog.execute(conn)
      })
    },
  )
}

pub fn heard_postgres() -> Port(Postgres, Order, Int, Nil, Order) {
  port.postgres(
    load: fn(db, order: Order) {
      port.optional(db, fn(conn) {
        pog.query("SELECT times FROM heard WHERE id = $1::text")
        |> pog.parameter(pog.text(order.id))
        |> pog.returning(d.at([0], d.int))
        |> pog.execute(conn)
      })
      |> result.map(fn(times) { #(option.unwrap(times, 0), Nil) })
    },
    save: fn(db, step: port.Step(Order, Int, Order)) {
      port.wrote(db, rows: 1, query: fn(conn) {
        pog.query(
          "INSERT INTO heard VALUES ($1, $2, $3) ON CONFLICT (id) DO UPDATE SET times = excluded.times",
        )
        |> pog.parameter(pog.text(step.change.id))
        |> pog.parameter(pog.int(step.after))
        |> pog.parameter(pog.int(step.change.total))
        |> pog.execute(conn)
      })
    },
  )
}

/// The orders after this one, for an import.
pub fn past(
  size: Int,
) -> fn(port.Db(port.Reading), Option(Order)) ->
  Result(List(Order), port.Failure) {
  fn(db, after: Option(Order)) {
    let after = option.map(after, fn(order) { order.id }) |> option.unwrap("")
    port.rows(db, fn(conn) {
      pog.query(
        "SELECT id, total FROM orders WHERE id > $1::text ORDER BY id LIMIT "
        <> int.to_string(size),
      )
      |> pog.parameter(pog.text(after))
      |> pog.returning({
        use id <- d.field(0, d.string)
        use total <- d.field(1, d.int)
        d.success(Order(id, total))
      })
      |> pog.execute(conn)
    })
  }
}

pub fn numbered(prefix: String, n: Int) -> String {
  prefix <> string.pad_start(int.to_string(n), to: 6, with: "0")
}
