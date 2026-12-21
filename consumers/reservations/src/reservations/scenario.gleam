//// One scenario per context, run by both entry points: the two ports of a
//// workflow must answer every command alike and keep the same state. `read`
//// is how the store's backend is read.

import folio/runtime.{type Store, Accepted, Refused}
import gleam/dict
import gleam/option.{type Option, Some}
import gleam/string
import reservations/contract.{
  type HoldCommand, type StockCommand, Cancel, Confirm, Expire, Place, Restock,
  SetStock,
}
import reservations/inventory.{type Inventory, type Sku, Hold, Sku}
import reservations/orders.{type Orders, type View, Line, Order, View}

pub fn holds(
  store: Store(m),
  inv: Inventory(m),
  read: fn(Store(m), String) -> Option(Sku),
) -> Nil {
  let assert Ok(now) = runtime.now(store)
  let due = now + 600_000
  let place = fn(hold, quantity) { Place("S", hold, "", quantity, due) }
  let hold = fn(store, id, command: HoldCommand, expected) {
    let assert Ok(#(store, outcome)) =
      runtime.submit(store, id, inv.hold, command)
    let assert True = outcome == expected as { id <> string.inspect(outcome) }
    store
  }
  let stock = fn(store, id, command: StockCommand, expected) {
    let assert Ok(#(store, outcome)) =
      runtime.submit(store, id, inv.stock, command)
    let assert True = outcome == expected as { id <> string.inspect(outcome) }
    store
  }
  let store =
    store
    |> hold("s1", place("h1", 1), Refused(contract.UnknownSku))
    |> hold("s2", Confirm("S", "h1"), Refused(contract.UnknownHold))
    |> stock("s3", Restock("S", 0), Refused(contract.InvalidStock))
    |> stock("s4", Restock("S", 3), Accepted(3))
    |> stock("s5", Restock("S", 2), Accepted(5))
    |> hold("s6", place("h1", 2), Accepted(contract.Placed(3)))
    |> hold("s7", place("h1", 1), Refused(contract.HoldExists))
    |> hold("s8", place("h2", 4), Refused(contract.Oversubscribed(4, 3)))
    |> hold("s9", place("h2", 3), Accepted(contract.Placed(0)))
    |> hold("s10", Expire("S", "h1"), Refused(contract.NotYetDue))
    |> hold(
      "s11",
      Confirm("S", "h1"),
      Accepted(contract.Now(contract.Confirmed)),
    )
    |> stock("s12", SetStock("S", 1), Refused(contract.BelowConfirmed(2)))
    |> stock("s13", SetStock("S", 4), Refused(contract.BelowCommitted(5)))
    |> hold("s14", Cancel("S", "h2"), Accepted(contract.Now(contract.Released)))
    |> hold(
      "s15",
      Cancel("S", "h2"),
      Refused(contract.NotHeld(contract.Released)),
    )
    |> stock("s16", SetStock("S", 2), Accepted(2))
    |> hold("s17", place("h3", 1), Refused(contract.Oversubscribed(1, 0)))
    |> hold("s18", Cancel("S", "h1"), Accepted(contract.Now(contract.Released)))
    |> hold("s19", place("h3", 2), Accepted(contract.Placed(0)))
  let assert True =
    read(store, "S")
    == Some(Sku(
      stock: 2,
      holds: dict.from_list([
        #("h1", Hold("", 2, due, contract.Released)),
        #("h2", Hold("", 3, due, contract.Released)),
        #("h3", Hold("", 2, due, contract.Held)),
      ]),
    ))
  Nil
}

/// The lines are named out of order: both ports return them sorted.
pub fn placing(
  store: Store(m),
  ord: Orders(m),
  read: fn(Store(m), String) -> View,
) -> Nil {
  let submit = fn(store, id, command, expected) {
    let assert Ok(#(store, outcome)) =
      runtime.submit(store, id, ord.order, command)
    let assert True = outcome == expected as { id <> string.inspect(outcome) }
    store
  }
  let place = fn(lines) { orders.PlaceOrder("s", "eva", lines, 9) }
  let lines = [#("b", 1), #("c", 2), #("B", 3)]
  let store =
    store
    |> submit(
      "s1",
      orders.Reply("s", "b", orders.Granted),
      Refused(orders.UnknownOrder),
    )
    |> submit("s2", place([]), Refused(orders.EmptyOrder))
    |> submit("s3", place([#("b", 0)]), Refused(orders.InvalidLine("b")))
    |> submit(
      "s4",
      place([#("b", 1), #("b", 1)]),
      Refused(orders.DuplicateLine("b")),
    )
    |> submit("s5", place(lines), Accepted(orders.Pending))
    |> submit("s6", place(lines), Refused(orders.OrderExists))
    |> submit(
      "s7",
      orders.Reply("s", "c", orders.Granted),
      Accepted(orders.Pending),
    )
    |> submit(
      "s8",
      orders.Reply("s", "c", orders.Granted),
      Refused(orders.Stale("c")),
    )
  let assert True =
    read(store, "s")
    == View(Some(Order("eva", 9, orders.Pending)), [
      #("B", Line(3, orders.Requested)),
      #("b", Line(1, orders.Requested)),
      #("c", Line(2, orders.Held)),
    ])
  Nil
}
