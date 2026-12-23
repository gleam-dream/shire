//// The link that joins the two contexts, in memory and on PostgreSQL. What
//// came of each command, an answer or a refusal, goes back over it. A hold
//// that lapsed needs no message of its own: its confirmation is refused.

import reservations/contract.{
  type HoldCommand, Cancel, Confirm, Expire, Place, Remove,
}
import reservations/inventory.{type Inventory}
import reservations/orders.{type Orders}
import shire/link.{type Link}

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
        // Orders never send an expiry, but the contract has it. The order that
        // had a hold removed is gone, and refuses this.
        Cancel(..), _ | Expire(..), _ | Remove(..), _ -> orders.CancelDone
      })
    },
  )
}
