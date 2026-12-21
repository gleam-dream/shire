//// The receivers that connect the two contexts. Folio gives each outlet a
//// stable message ID and delivers at least once; the receiver submits
//// under that ID, so the receiving context deduplicates it.
////
//// A refusal cannot carry effects, so inventory cannot publish "your hold
//// was refused" itself. The answer to each command therefore travels back
//// on the acknowledgement path: the orders outlet's receiver submits the
//// command to inventory, reads the typed outcome, and submits it to orders
//// as a reply under a derived ID. Only spontaneous inventory facts (a hold
//// lapsed) use inventory's own outlet.

import folio/error.{type Fault}
import folio/runtime.{type Store}
import gleam/result
import reservations/contract.{
  type HoldAnswer, type HoldCommand, type HoldEvent, type HoldRefusal, Cancel,
  Confirm, Expire, Place,
}
import reservations/inventory.{type Inventory}
import reservations/orders.{type Orders}

/// The ID of the reply derived from a command's message ID. Deterministic,
/// so a redelivered command yields the same reply ID and payload.
pub fn reply_id(id: String) -> String {
  id <> ":reply"
}

/// Translate inventory's recorded outcome into the reply orders expects.
pub fn reply(
  command: HoldCommand,
  outcome: runtime.Outcome(HoldAnswer, HoldRefusal),
) -> Result(orders.HoldReply, Fault) {
  case command, outcome {
    Place(..), runtime.Accepted(_) -> Ok(orders.Granted)
    Place(..), runtime.Refused(r) ->
      Ok(orders.Rejected(contract.refusal_tag(r)))
    Confirm(..), runtime.Accepted(_) -> Ok(orders.ConfirmAccepted)
    Confirm(..), runtime.Refused(r) ->
      Ok(orders.ConfirmRejected(contract.refusal_tag(r)))
    // Released now, or already expired or released: nothing is held.
    Cancel(..), runtime.Accepted(_) | Cancel(..), runtime.Refused(_) ->
      Ok(orders.CancelDone)
    Expire(..), _ -> Error(error.Invalid("orders never send expire"))
    _, runtime.Owed
    | _, runtime.ReferenceViolation(_)
    | _, runtime.InvariantViolation(_)
    -> Error(error.Invalid("unexpected inventory outcome"))
  }
}

/// Deliver one orders command to inventory and its answer back to orders.
/// Returns both stores (they change only in memory) and the reply outcome.
/// Each context stamps its own turn: no sender's clock is passed on.
pub fn command(
  stock: Store(m),
  inv: Inventory(mode),
  book: Store(n),
  ord: Orders(mode),
  id: String,
  command: HoldCommand,
) -> Result(
  #(
    Store(m),
    Store(n),
    runtime.Outcome(orders.OrderStatus, orders.OrderRefusal),
  ),
  Fault,
) {
  use #(stock, outcome) <- result.try(runtime.submit(
    stock,
    id,
    inv.hold,
    command,
  ))
  use answer <- result.try(reply(command, outcome))
  use #(book, outcome) <- result.map(runtime.submit(
    book,
    reply_id(id),
    ord.order,
    orders.Reply(command.hold, command.sku, answer),
  ))
  #(stock, book, outcome)
}

/// Deliver one inventory event to orders. A hold placed by someone other
/// than an order carries no reference and is never published.
pub fn event(
  book: Store(n),
  ord: Orders(mode),
  id: String,
  event: HoldEvent,
) -> Result(
  #(Store(n), runtime.Outcome(orders.OrderStatus, orders.OrderRefusal)),
  Fault,
) {
  runtime.submit(
    book,
    id,
    ord.order,
    orders.Reply(event.reference, event.sku, orders.Expired),
  )
}
