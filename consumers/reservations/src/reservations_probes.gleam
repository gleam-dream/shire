//// Runnable reproductions for FRICTION.md: `gleam run -m reservations_probes`.

import folio
import folio/runtime
import gleam/io
import gleam/list
import reservations/contract.{Confirm, Place, SetStock}
import reservations/inventory

/// Turn time is whatever the caller passes. On one instance a later turn
/// may carry an earlier `now`, and Folio accepts it. A rule that counted a
/// hold as free once `now >= expires_at` would therefore oversubscribe; the
/// inventory rule counts by stored status instead.
fn time_runs_backwards() -> Nil {
  let assert Ok(inv) = inventory.new("inventory")
  let s = runtime.memory(inv.definition)
  let assert Ok(#(s, folio.Accepted(1))) =
    runtime.submit(s, "stock", 0, inv.stock, SetStock("A", 1))
  let assert Ok(#(s, folio.Accepted(contract.Placed(0)))) =
    runtime.submit(s, "p1", 10, inv.hold, Place("A", "h1", "", 1, 100))
  let assert Ok(#(s, folio.Refused(contract.Lapsed))) =
    runtime.submit(s, "late", 150, inv.hold, Confirm("A", "h1"))
  // Time-based usage at 150 would count h1 as free and admit a new hold.
  let assert Ok(rows) = runtime.inspect(s, inv.holds("A"))
  let by_time =
    inventory.usage(
      list.filter_map(rows, fn(r) {
        case { r.1 }.expires_at > 150 {
          True -> Ok(r.1)
          False -> Error(Nil)
        }
      }),
    )
  let assert Ok(0) = inventory.admit(1, by_time, 1)
  // The state-based rule refuses it.
  let assert Ok(#(s, folio.Refused(contract.Oversubscribed(1, 0)))) =
    runtime.submit(s, "p2", 150, inv.hold, Place("A", "h2", "", 1, 400))
  // And a confirmation stamped before the expiry is accepted after a turn
  // stamped after it: time ran backwards on the same instance.
  let assert Ok(#(_, folio.Accepted(contract.Now(contract.Confirmed)))) =
    runtime.submit(s, "early", 99, inv.hold, Confirm("A", "h1"))
  io.println(
    "probe: a turn at now=99 was accepted after a turn at now=150 on the same instance; a time-based capacity rule would have admitted a second hold and oversubscribed",
  )
}

pub fn main() -> Nil {
  time_runs_backwards()
}
