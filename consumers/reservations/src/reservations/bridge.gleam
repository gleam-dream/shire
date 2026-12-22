//// The links that join the two contexts, in memory and on PostgreSQL.
////
//// A refusal cannot carry effects, so inventory cannot publish "your hold was
//// refused" itself. What came of each command, an answer or a refusal, goes
//// back over the link that brought the command. Only what inventory finds out
//// by itself, that a hold lapsed, uses inventory's own outlet.

import folio/link.{type Link}
import reservations/contract.{
  type HoldCommand, type HoldEvent, Cancel, Confirm, Expire, Place,
}
import reservations/inventory.{type Inventory}
import reservations/orders.{type Orders}

/// Orders' commands go to inventory, and what came of each comes back.
pub fn commands(ord: Orders(m), inv: Inventory(n)) -> Link {
  link.request(
    from: ord.commands,
    to: inv.hold,
    command: fn(c) { c },
    reply: ord.order,
    with: fn(command: HoldCommand, outcome) {
      orders.Reply(command.hold, command.sku, case command, outcome {
        Place(..), Ok(_) -> orders.Granted
        Place(..), Error(r) -> orders.Rejected(contract.refusal_tag(r))
        Confirm(..), Ok(_) -> orders.ConfirmAccepted
        Confirm(..), Error(r) -> orders.ConfirmRejected(contract.refusal_tag(r))
        // Released now, or already expired or released: nothing is held.
        Cancel(..), _ -> orders.CancelDone
        // Orders never send it, but the contract has it.
        Expire(..), _ -> orders.Expired
      })
    },
  )
}

/// Inventory tells orders that a hold lapsed.
pub fn events(inv: Inventory(m), ord: Orders(n)) -> Link {
  link.forward(from: inv.events, to: ord.order, command: fn(e: HoldEvent) {
    orders.Reply(e.reference, e.sku, orders.Expired)
  })
}
