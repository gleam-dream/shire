//// One list of commands per context for both of its stores, which
//// `folio/conformance` compares, with what each command must come to and what
//// the store must hold at the end.

import folio/conformance.{type Step, call, only_postgres}
import folio/error
import gleam/dict
import gleam/option.{type Option, Some}
import gleam/string
import reservations/contract.{
  Cancel, Confirm, Expire, Place, Remove, Restock, SetStock,
}
import reservations/inventory.{type Inventory, type Sku, Hold, Sku}
import reservations/orders.{type Orders, type View, Line, Order, View}

/// PostgreSQL alone ends such a turn; memory has no columns.
fn unfit(step: Step) -> #(Step, String) {
  let fault = error.Port("a parameter does not fit int8")
  #(
    only_postgres(step, fails: fault),
    "failed " <> string.inspect(fault) <> " on PostgreSQL alone",
  )
}

/// The most that a `bigint` column holds.
const most = 9_223_372_036_854_775_807

/// Commands about the SKU "S", whose holds expire at `due`.
pub fn holds(inv: Inventory(mode), due: Int) -> List(#(Step, String)) {
  let place = fn(id, hold, quantity) {
    call(id, inv.hold, Place("S", hold, quantity, due))
  }
  [
    #(place("s1", "h1", 1), "refused UnknownSku"),
    #(call("s2", inv.hold, Confirm("S", "h1")), "refused UnknownHold"),
    #(call("s3", inv.stock, Restock("S", 0)), "refused InvalidStock"),
    #(call("s4", inv.stock, Restock("S", 3)), "accepted 3"),
    // The restock fits the column, and the new level does not.
    unfit(call("past", inv.stock, Restock("S", most))),
    #(call("s5", inv.stock, Restock("S", 2)), "accepted 5"),
    #(place("s6", "h1", 2), "accepted Placed(3)"),
    #(place("s7", "h1", 1), "refused HoldExists"),
    #(place("s8", "h2", 4), "refused Oversubscribed(4, 3)"),
    #(place("s9", "h2", 3), "accepted Placed(0)"),
    #(call("s10", inv.hold, Expire("S", "h1")), "refused NotYetDue"),
    #(call("s11", inv.hold, Confirm("S", "h1")), "accepted Now(Confirmed)"),
    #(call("s12", inv.stock, SetStock("S", 1)), "refused BelowConfirmed(2)"),
    #(call("s13", inv.stock, SetStock("S", 4)), "refused BelowCommitted(5)"),
    #(call("s14", inv.hold, Cancel("S", "h2")), "accepted Now(Released)"),
    #(call("s15", inv.hold, Cancel("S", "h2")), "refused NotHeld(Released)"),
    #(call("s16", inv.stock, SetStock("S", 2)), "accepted 2"),
    #(place("s17", "h3", 1), "refused Oversubscribed(1, 0)"),
    #(call("s18", inv.hold, Cancel("S", "h1")), "accepted Now(Released)"),
    // A held one gives back what it took, and a confirmed one leaves with it.
    #(place("s19", "h4", 1), "accepted Placed(1)"),
    #(call("s20", inv.hold, Remove("S", "h4")), "accepted Now(Held)"),
    #(call("s21", inv.hold, Remove("S", "h4")), "refused UnknownHold"),
    #(place("s22", "h4", 1), "accepted Placed(1)"),
    #(call("s23", inv.hold, Confirm("S", "h4")), "accepted Now(Confirmed)"),
    #(call("s24", inv.hold, Remove("S", "h4")), "accepted Now(Confirmed)"),
    #(call("s25", inv.stock, Restock("S", 1)), "accepted 2"),
    #(place("s26", "h3", 2), "accepted Placed(0)"),
  ]
}

pub fn held(due: Int) -> Option(Sku) {
  Some(Sku(
    stock: 2,
    holds: dict.from_list([
      #("h1", Hold(2, due, contract.Released)),
      #("h2", Hold(3, due, contract.Released)),
      #("h3", Hold(2, due, contract.Held)),
    ]),
  ))
}

/// Commands about the order "s", and about "t", which is removed. Its lines are named out of order: both ports
/// return them sorted.
pub fn placing(ord: Orders(mode)) -> List(#(Step, String)) {
  let place = fn(id, lines) {
    call(id, ord.order, orders.PlaceOrder("s", "eva", lines, 9))
  }
  let granted = fn(id, sku) {
    call(id, ord.order, orders.Reply("s", sku, orders.Granted))
  }
  let lines = [#("b", 1), #("c", 2), #("B", 3)]
  [
    #(granted("s1", "b"), "refused UnknownOrder"),
    #(place("s2", []), "refused EmptyOrder"),
    #(place("s3", [#("b", 0)]), "refused InvalidLine(\"b\")"),
    #(place("s4", [#("b", 1), #("b", 1)]), "refused DuplicateLine(\"b\")"),
    // The order and its first line are written before the line that fails.
    unfit(place("past", [#("a", 1), #("b", most + 1)])),
    #(place("s5", lines), "owed"),
    #(place("s6", lines), "refused OrderExists"),
    #(granted("s7", "c"), "accepted Pending"),
    #(granted("s8", "c"), "refused Stale(\"c\")"),
    #(call("s9", ord.order, orders.RemoveOrder("s")), "refused Unfinished"),
    #(
      call("s10", ord.order, orders.PlaceOrder("t", "eva", [#("a", 1)], 9)),
      "owed",
    ),
    #(
      call("s11", ord.order, orders.Reply("t", "a", orders.Rejected("no"))),
      "accepted Failed",
    ),
    #(call("s12", ord.order, orders.RemoveOrder("t")), "accepted Failed"),
    #(call("s13", ord.order, orders.RemoveOrder("t")), "refused UnknownOrder"),
  ]
}

pub fn placed() -> View {
  View(Some(Order("eva", 9, orders.Pending)), [
    #("B", Line(3, orders.Requested)),
    #("b", Line(1, orders.Requested)),
    #("c", Line(2, orders.Held)),
  ])
}
