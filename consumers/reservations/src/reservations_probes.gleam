//// Runnable reproductions for FRICTION.md: `gleam run -m reservations_probes`.

import folio/error
import folio/runtime
import gleam/dict
import gleam/io
import reservations/contract.{Confirm, Place, SetStock}
import reservations/inventory
import reservations/moment

/// Turn time belongs to the store (P6). A PostgreSQL store takes no time
/// at all: its turns are stamped with the database clock, and passing one,
/// or setting its clock with `runtime.at`, does not compile
/// (`scripts/rejections`). A memory store's clock only moves forward. So a
/// confirmation can no longer be stamped before an expiry after a turn
/// stamped after it, which is how a time-based capacity rule could have
/// oversubscribed; the inventory rule still counts by stored status.
fn time_cannot_run_backwards() -> Nil {
  let assert Ok(inv) = inventory.new(inventory.memory())
  let s = runtime.memory(inv.definition, dict.new()) |> runtime.checked
  let assert Ok(#(s, runtime.Accepted(1))) =
    runtime.submit(s, "stock", inv.stock, SetStock("A", 1))
  let assert Ok(s) = runtime.at(s, moment.timestamp(10))
  let assert Ok(#(s, runtime.Accepted(contract.Placed(0)))) =
    runtime.submit(s, "p1", inv.hold, Place("A", "h1", 1, 100))
  let assert Ok(s) = runtime.at(s, moment.timestamp(150))
  let assert Ok(#(s, runtime.Refused(contract.Lapsed))) =
    runtime.submit(s, "late", inv.hold, Confirm("A", "h1"))
  // Time-based usage at 150 would count h1 as free and admit a new hold.
  let assert Ok(sku) = dict.get(runtime.data(s), "A")
  let by_time =
    inventory.usage(dict.filter(sku.holds, fn(_, h) { h.expires_at > 150 }))
  let assert Ok(0) = inventory.admit(1, by_time.taken, 1)
  // The state-based rule refuses it.
  let assert Ok(#(s, runtime.Refused(contract.Oversubscribed(1, 0)))) =
    runtime.submit(s, "p2", inv.hold, Place("A", "h2", 1, 400))
  // The clock cannot go back to before the expiry, so a confirmation after
  // the late one is decided at 150 too, and lapses.
  let assert Error(error.Invalid("time")) = runtime.at(s, moment.timestamp(99))
  let assert Ok(#(_, runtime.Refused(contract.Lapsed))) =
    runtime.submit(s, "early", inv.hold, Confirm("A", "h1"))
  io.println(
    "probe: runtime.at refused 99 after 150 on a memory store and a PostgreSQL store takes no time, so the confirmation stayed Lapsed and a time-based capacity rule could not be fed a backwards turn",
  )
}

pub fn main() -> Nil {
  time_cannot_run_backwards()
}
