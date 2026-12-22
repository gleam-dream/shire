//// A shop announces that an order was placed, and two contexts hear of it. The
//// shop names neither of them. In memory; on PostgreSQL the same links go to
//// `runtime.link`.

import folio/codec.{type Codec}
import folio/context.{type Definition}
import folio/event.{type Event}
import folio/link.{type Link}
import folio/port.{type Memory}
import folio/runtime
import folio/schedule
import folio/simulation
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/int
import gleam/io
import gleam/list

pub type Order {
  Order(id: String, lines: List(Line))
}

pub type Line {
  Line(sku: String, cents: Int)
}

/// One change for the whole transition. The order and its total come to be
/// together, so they are fields of one record. An order has any number of
/// lines, so those are a list.
pub type Placed {
  Placed(order: String, total: Int, lines: List(Line))
}

type Shop {
  Shop(
    definition: Definition(Memory(Dict(String, Placed))),
    place: Address(Order, Int, String),
    placed: Event(Placed),
  )
}

fn shop() -> Shop {
  let shop = context.new("shop") |> context.revision(1)
  let #(shop, placed) =
    event.declare(
      shop,
      "order_placed",
      key: fn(placed: Placed) { placed.order },
      command: placed_codec(),
    )
  let #(shop, place) =
    workflow.apart(
      shop,
      "place",
      identity: codec.text,
      key: fn(order: Order) { order.id },
      command: order_codec(),
      answer: codec.integer,
      refusal: codec.text,
    )
  let placing =
    workflow.define(
      place,
      kept(fn(order: Order) { order.id }),
      decide: fn(before, _, order, _) {
        let total = int.sum(list.map(order.lines, fn(line) { line.cents }))
        case before {
          Ok(_) -> Refuse("placed before")
          Error(Nil) -> Accept(total, Placed(order.id, total, order.lines))
        }
      },
      evolve: fn(_, change) { Ok(change) },
      react: fn(step, _) { [event.announce(placed, step.change)] },
    )
  let assert Ok(definition) = shop |> context.workflow(placing) |> context.build
  Shop(definition:, place:, placed:)
}

type Listener(c) {
  Listener(
    definition: Definition(Memory(Dict(String, c))),
    take: Address(#(String, c), Nil, String),
  )
}

/// A context that keeps one thing for each order, and refuses a second.
fn listener(name: String, holds: Codec(c)) -> Listener(c) {
  let #(ctx, take) =
    workflow.apart(
      context.new(name) |> context.revision(1),
      "take",
      identity: codec.text,
      key: fn(told: #(String, c)) { told.0 },
      command: codec.pair(codec.text, holds),
      answer: codec.unit,
      refusal: codec.text,
    )
  let taking =
    workflow.define(
      take,
      kept(fn(told: #(String, c)) { told.0 }),
      decide: fn(before, _, told: #(String, c), _) {
        case before {
          Ok(_) -> Refuse("known")
          Error(Nil) -> Accept(Nil, told.1)
        }
      },
      evolve: fn(_, change) { Ok(change) },
      react: fn(_, _) { [] },
    )
  let assert Ok(definition) = ctx |> context.workflow(taking) |> context.build
  Listener(definition:, take:)
}

fn kept(key: fn(c) -> String) {
  port.memory(
    load: fn(all, command) { #(dict.get(all, key(command)), Nil) },
    save: fn(all, step: port.Step(c, Result(v, Nil), v)) {
      dict.insert(all, key(step.command), step.change)
    },
  )
}

fn listeners(
  placed: Event(Placed),
  billing: Listener(Int),
  shipping: Listener(List(String)),
) -> List(Link) {
  [
    event.subscribe(placed, "billing", to: billing.take, command: fn(placed) {
      #(placed.order, placed.total)
    }),
    event.subscribe(placed, "shipping", to: shipping.take, command: fn(placed) {
      #(placed.order, list.map(placed.lines, fn(line) { line.sku }))
    }),
  ]
}

type World {
  World(owed: Dict(String, Int), parcels: Dict(String, List(String)))
}

pub fn main() -> Nil {
  let shop = shop()
  let billing = listener("billing", codec.integer)
  let shipping = listener("shipping", codec.list(codec.text))
  let order = fn(id) { Order(id, [Line("tea", 400), Line("pot", 2500)]) }
  let assert Ok(sim) =
    simulation.new(
      world: World(dict.new(), dict.new()),
      contexts: [
        simulation.context(
          runtime.memory(shop.definition, dict.new()),
          fn(w, _) { w },
        ),
        simulation.context(
          runtime.memory(billing.definition, dict.new()),
          fn(w, s) { World(..w, owed: runtime.data(s)) },
        ),
        simulation.context(
          runtime.memory(shipping.definition, dict.new()),
          fn(w, s) { World(..w, parcels: runtime.data(s)) },
        ),
      ],
      links: listeners(shop.placed, billing, shipping),
      calls: [
        simulation.call("first", shop.place, order("1")),
        simulation.call("second", shop.place, order("2")),
      ],
      always: fn(_) { Ok(Nil) },
      idle: fn(_) { Ok(Nil) },
      settled: fn(w: World) {
        use id <- list.try_each(["1", "2"])
        case dict.get(w.owed, id), dict.get(w.parcels, id) {
          Ok(2900), Ok(["tea", "pot"]) -> Ok(Nil)
          _, _ -> Error("a listener did not hear of order " <> id)
        }
      },
    )
  int.range(from: 0, to: 100, with: Nil, run: fn(_, seed) {
    case simulation.explore(sim, seed, 30) {
      Ok(_) -> Nil
      Error(failure) -> panic as schedule.show(failure)
    }
  })
  io.println("Both listeners heard of every order across 100 schedules")
}

fn placed_codec() -> Codec(Placed) {
  codec.map(
    codec.pair(codec.text, codec.pair(codec.integer, codec.list(line()))),
    format: "placed",
    into: fn(placed: Placed) { #(placed.order, #(placed.total, placed.lines)) },
    from: fn(told) { Ok(Placed(told.0, told.1.0, told.1.1)) },
  )
}

fn order_codec() -> Codec(Order) {
  codec.map(
    codec.pair(codec.text, codec.list(line())),
    format: "order",
    into: fn(order: Order) { #(order.id, order.lines) },
    from: fn(told) { Ok(Order(told.0, told.1)) },
  )
}

fn line() -> Codec(Line) {
  codec.map(
    codec.pair(codec.text, codec.integer),
    format: "line",
    into: fn(line: Line) { #(line.sku, line.cents) },
    from: fn(told) { Ok(Line(told.0, told.1)) },
  )
}
