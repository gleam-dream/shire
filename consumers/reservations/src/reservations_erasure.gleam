//// One customer erased from both contexts, across the link between them:
//// `SHIRE_SOCKET=<dir> gleam run -m reservations_erasure` (see run.sh).
////
//// Orders knows the customer. Inventory has only the IDs of their orders,
//// which here hold the customer's name, so that every table of both databases
//// can be looked through for it. Work is delivered by hand, one item after
//// another, and what waits is known at each step.

import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/otp/actor
import gleam/result
import gleam/string
import pog
import reservations/bridge
import reservations/contract
import reservations/inventory
import reservations/moment
import reservations/orders
import reservations/readback
import shire/error
import shire/port.{type Postgres}
import shire/runtime.{type Store, Erasure}

@external(erlang, "reservations_ffi", "socket")
fn socket() -> String

const customer = "Ada Quarrington"

const person = "Quarrington"

fn pool(database: String) -> process.Name(pog.Message) {
  let name = process.new_name("erasure_pool")
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.user("shire_test")
    |> pog.database(database)
    |> pog.host(socket())
    |> pog.port(5432)
    |> pog.pool_size(4)
    |> pog.start
  name
}

pub fn main() -> Nil {
  let #(shelves, book) = #(pool("erasure_inventory"), pool("erasure_orders"))
  let assert Ok(inv) = inventory.new(inventory.postgres())
  let assert Ok(ord) = orders.new(orders.postgres())
  let assert Ok(stock) = runtime.open(inv.definition, shelves)
  let assert Ok(ordering) = runtime.open(ord.definition, book)
  let stock = runtime.checked(stock)
  let assert Ok(ordering) =
    runtime.link(
      runtime.checked(ordering),
      bridge.commands(ord, inv),
      to: stock,
    )
  let deliver = fn() { deliver(ordering, stock) }

  let assert Ok(now) = runtime.now(stock) |> result.map(moment.unix)
  let assert Ok(#(_, runtime.Accepted(10))) =
    runtime.submit(stock, "stock", inv.stock, contract.SetStock("A", 10))
  let place = fn(id, customer, lines) {
    orders.PlaceOrder(id, customer, lines, now + 600_000)
    |> runtime.submit(ordering, id, ord.order, _)
  }
  // One order that completes, one that fails and gives a hold back, and one
  // of somebody else.
  let kept = "Quarrington-1"
  let assert Ok(#(_, runtime.Owed)) = place(kept, customer, [#("A", 3)])
  let assert Ok(#(_, runtime.Owed)) =
    place("Quarrington-2", customer, [#("A", 1), #("C", 1)])
  let assert Ok(#(_, runtime.Owed)) = place("other", "Eva", [#("A", 2)])
  let assert Ok([asked, ..]) = runtime.ready(ordering, 10)
  deliver()
  let assert [
    "orders.lines",
    "orders.orders",
    "orders.shire_instances",
    "orders.shire_journal",
    "orders.shire_obligations",
  ] = named(book)
  let assert [
    "inventory.holds",
    "inventory.shire_instances",
    "inventory.shire_journal",
  ] = named(shelves)

  // The entry in the application's list of erasures: the customer and the IDs,
  // which only the rows that go now could name.
  let assert Ok([_, _] as ids) = orders.of_customer(ordering, customer)
  let at_orders = orders.about(customer, ids)
  let at_inventory = inventory.about(ids)
  list.index_map(ids, fn(id, n) {
    let assert Ok(#(_, runtime.Accepted(_))) =
      runtime.submit(
        ordering,
        "erasure-17/" <> string.inspect(n),
        ord.order,
        orders.RemoveOrder(id),
      )
  })
  // Inventory has not heard of it: its hold is still there, and orders says
  // that something waits.
  let assert Ok(Erasure(_, [_, _], [])) = runtime.erase(ordering, at_orders)
  let assert ["orders.shire_pending"] = named(book)
  let assert True = list.contains(named(shelves), "inventory.holds")

  // The sender first, until nothing waits there. Then no message about the
  // customer can come to inventory any more.
  deliver()
  let assert Ok(Erasure(4, [], [])) = runtime.erase(ordering, at_orders)
  let assert Ok(Erasure(0, [], [])) = runtime.erase(ordering, at_orders)
  let assert [] = named(book)
  let assert ["inventory.shire_instances", "inventory.shire_journal"] =
    named(shelves)
  let assert Ok(Erasure(_, [], [])) = runtime.erase(stock, at_inventory)
  let assert Ok(Erasure(0, [], [])) = runtime.erase(stock, at_inventory)
  let assert [] = named(shelves)

  // A request and a delivery done again run nothing, on either side.
  let assert Error(error.Erased) = place(kept, customer, [#("A", 3)])
  let assert Error(error.Erased) = runtime.deliver(ordering, asked)
  let assert Error(error.Erased) =
    runtime.submit(
      stock,
      "shire:orders:" <> runtime.id(asked),
      inv.hold,
      contract.Place("A", kept, 3, now + 600_000),
    )
  let assert [] = list.append(named(book), named(shelves))
  // The goods of the order that completed are gone, and Eva has hers.
  let assert Ok(shelf) = inventory.stored(stock, "A")
  let assert #(7, 2, 0) = readback.within_stock(shelf)
  let assert Ok([]) = inventory.audit(stock)
  let assert Ok(view) = orders.stored(ordering, "other")
  let assert orders.Complete = readback.order(view).status
  let assert Ok(runtime.Reproduced) = runtime.replay(ordering, "other")
  io.println(
    "postgres: a customer was erased from orders, and from inventory across the link; no table of either database names them, and repeated messages ran nothing",
  )
}

/// Deliver what is due in both contexts until nothing is.
fn deliver(ordering: Store(Postgres), stock: Store(Postgres)) -> Nil {
  let each = fn(store) {
    let assert Ok(due) = runtime.ready(store, 50)
    list.each(due, fn(ticket) {
      let assert Ok(_) = runtime.deliver(store, ticket)
    })
    due == []
  }
  case each(ordering), each(stock) {
    True, True -> Nil
    _, _ -> deliver(ordering, stock)
  }
}

/// The tables with a row that names the customer: see `scripts/named.sql`.
fn named(pool: process.Name(pog.Message)) -> List(String) {
  let assert Ok(found) =
    pog.query("SELECT name FROM public.named($1)")
    |> pog.parameter(pog.text(person))
    |> pog.returning(d.at([0], d.string))
    |> pog.execute(pog.named_connection(pool))
  found.rows
}
