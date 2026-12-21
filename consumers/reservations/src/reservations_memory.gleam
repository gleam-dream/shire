//// Memory entry point: `gleam run -m reservations_memory`.
////
//// `folio/simulation` schedules one memory store, so the inventory context
//// is simulated on its own: a fixed schedule (oversubscription, lost reply,
//// confirm racing expiry in both orders, duplicate deadline delivery) and
//// explored schedules that must keep the stock rule and replay exactly.
//// Outlets cannot be delivered in memory, so the cross-context protocol is
//// driven by hand: the test plays the transport, re-deriving each message
//// the sending context published, and calls the same receivers
//// (`reservations/bridge`) the PostgreSQL run connects.

import folio
import folio/error
import folio/runtime.{type Store}
import folio/simulation as sim
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/string
import reservations/bridge
import reservations/contract.{
  Cancel, Confirm, Expire, HoldLapsed, Place, SetStock,
}
import reservations/inventory.{type Inventory}
import reservations/orders.{type Orders}
import reservations/readback

fn stocked(
  inv: Inventory,
  levels: List(#(String, Int)),
) -> Store(folio.Memory) {
  list.fold(levels, runtime.memory(inv.definition), fn(s, level) {
    let assert Ok(#(s, folio.Accepted(_))) =
      runtime.submit(
        s,
        "stock-" <> level.0,
        inv.stock,
        SetStock(level.0, level.1),
      )
    s
  })
}

fn status(store: Store(m), inv: Inventory, sku: String, hold: String) {
  let assert Some(h) = readback.hold(store, inv, sku, hold)
  h.status
}

/// A hold outcome as a delivery recorded it, decoded with the hold
/// address's own codecs.
fn held(
  outcome: folio.Outcome(String, String),
) -> folio.Outcome(contract.HoldAnswer, contract.HoldRefusal) {
  case outcome {
    folio.Accepted(text) -> {
      let assert Ok(answer) = contract.hold_answer().decode(text)
      folio.Accepted(answer)
    }
    folio.Refused(text) -> {
      let assert Ok(reason) = contract.hold_refusal().decode(text)
      folio.Refused(reason)
    }
    folio.Owed -> folio.Owed
    folio.ReferenceViolation(table) -> folio.ReferenceViolation(table)
    folio.InvariantViolation(name) -> folio.InvariantViolation(name)
  }
}

/// Answers, and the outcomes of delivered hold deadlines.
fn answers(run: sim.Run) -> List(String) {
  list.filter_map(run.trace, fn(frame) {
    case frame.observation {
      sim.Answer(id, answer) -> Ok(id <> " " <> answer)
      sim.Tentative(id, answer) -> Ok(id <> " ~" <> answer)
      sim.Lost(id) -> Ok(id <> " lost")
      sim.Failed(fault) -> Ok("failed " <> string.inspect(fault))
      sim.Delivered(sim.Delivery(target: "hold", ..), outcome) ->
        Ok("deadline " <> string.inspect(held(outcome)))
      sim.Advanced | sim.Delivered(_, _) -> Error(Nil)
    }
  })
}

fn fixed(inv: Inventory) -> Nil {
  let req = fn(id, command) { sim.request(id, inv.hold, command) }
  let stock = fn(id, command) { sim.request(id, inv.stock, command) }
  let confirm1 = req("c1", Confirm("A", "h1"))
  let schedule = [
    sim.Submit(req("p1", Place("A", "h1", "", 3, 100))),
    sim.Submit(req("p2", Place("A", "h2", "", 3, 100))),
    sim.Submit(req("p3", Place("A", "h2", "", 2, 100))),
    sim.DropReply(confirm1),
    sim.Submit(confirm1),
    sim.Submit(stock("s1", SetStock("A", 2))),
    sim.Submit(stock("s2", SetStock("A", 4))),
    sim.Advance(100),
    // At the expiry time, before the deadline turn has run.
    sim.Submit(req("c2", Confirm("A", "h2"))),
    sim.Duplicate(0),
    sim.Submit(req("c3", Confirm("A", "h2"))),
    sim.Submit(req("p4", Place("A", "h4", "", 2, 150))),
    sim.Advance(49),
    // One tick before expiry: the confirmation wins and disarms the deadline.
    sim.Submit(req("c4", Confirm("A", "h4"))),
    sim.Advance(1),
    sim.Submit(req("x4", Expire("A", "h4"))),
  ]
  let start = stocked(inv, [#("A", 5)])
  let assert Ok(run) = sim.run(start, schedule)
  let assert Ok(again) = sim.run(start, schedule)
  let assert True = run.trace == again.trace
  let assert [
    "p1 Accepted(Placed(2))",
    "p2 Refused(Oversubscribed(3, 2))",
    "p3 Accepted(Placed(0))",
    "c1 lost",
    "c1 Accepted(Now(Confirmed))",
    "s1 Refused(BelowConfirmed(3))",
    "s2 Refused(BelowCommitted(5))",
    "c2 Refused(Lapsed)",
    // The duplicated expiry deadline, recorded once.
    "deadline Accepted(Now(Expired))",
    "c3 Refused(NotHeld(Expired))",
    "p4 Accepted(Placed(0))",
    "c4 Accepted(Now(Confirmed))",
    "x4 Refused(NotHeld(Confirmed))",
  ] = answers(run)
    as string.inspect(answers(run))
  // After the duplicate delivery and the disarmed deadline nothing is due.
  let assert Ok(sim.Frame(150, _, [])) = list.last(run.trace)
  let assert #(5, 5, 0) = readback.within_stock(run.store, inv, "A")
  io.println(
    "memory: fixed inventory schedule (oversubscription refused, lost reply, confirm vs expiry both ways, duplicate deadline) replayed with identical trace",
  )
}

fn requests(inv: Inventory) -> List(sim.Request) {
  let place = fn(h, q, e) {
    sim.request("p-" <> h, inv.hold, Place("A", h, "", q, e))
  }
  let confirm = fn(h) { sim.request("c-" <> h, inv.hold, Confirm("A", h)) }
  let cancel = fn(h) { sim.request("x-" <> h, inv.hold, Cancel("A", h)) }
  [
    place("h1", 2, 4),
    place("h2", 3, 6),
    place("h3", 1, 3),
    place("h4", 4, 9),
    place("h5", 2, 2),
    place("h6", 1, 12),
    confirm("h1"),
    confirm("h2"),
    confirm("h4"),
    confirm("h6"),
    cancel("h2"),
    cancel("h3"),
    sim.request("s-low", inv.stock, SetStock("A", 3)),
    sim.request("s-high", inv.stock, SetStock("A", 9)),
    sim.request("s-mid", inv.stock, contract.Restock("A", 1)),
  ]
}

fn explored(inv: Inventory) -> Nil {
  let seeds =
    int.range(from: 0, to: 300, with: [], run: fn(acc, i) { [i, ..acc] })
  let start = stocked(inv, [#("A", 6)])
  let outcomes =
    list.fold(seeds, #(0, 0), fn(acc, seed) {
      let assert Ok(run) = sim.explore(start, requests(inv), seed, 80)
      let assert Ok(replay) = sim.run(start, run.schedule)
      let assert True = run.trace == replay.trace as int.to_string(seed)
      let _ = readback.within_stock(run.store, inv, "A")
      let refused =
        list.count(answers(run), fn(a) { string.contains(a, "Oversubscribed") })
      let expired =
        list.count(run.trace, fn(f) {
          case f.observation {
            sim.Delivered(_, _) -> True
            _ -> False
          }
        })
      #(acc.0 + refused, acc.1 + expired)
    })
  io.println(
    "memory: "
    <> int.to_string(list.length(seeds))
    <> " explored inventory schedules replayed identically and kept confirmed+held within stock ("
    <> int.to_string(outcomes.0)
    <> " oversubscriptions refused, "
    <> int.to_string(outcomes.1)
    <> " deadline deliveries)",
  )
}

/// An expiry with a reference publishes to the outlet. In memory the
/// outlet's ticket can never be delivered and stays ready forever.
fn stuck_outlet(inv: Inventory) -> Nil {
  let schedule = [
    sim.Submit(sim.request("p", inv.hold, Place("A", "h", "order-1", 1, 10))),
    sim.Advance(10),
    sim.Deliver(0),
    sim.Deliver(0),
    sim.Advance(1000),
    sim.Deliver(0),
  ]
  let assert Ok(run) = sim.run(stocked(inv, [#("A", 1)]), schedule)
  let assert [
    _,
    _,
    sim.Frame(10, sim.Delivered(_, _), [sim.Delivery(_, 10, "hold_events")]),
    sim.Frame(10, sim.Failed(error.Unbound("hold_events")), [_]),
    _,
    sim.Frame(1010, sim.Failed(error.Unbound("hold_events")), [_]),
  ] = run.trace
    as string.inspect(run.trace)
  io.println(
    "memory: an outlet message cannot be delivered in memory (Unbound(\"hold_events\")) and stays ready forever",
  )
}

type Both {
  Both(stock: Store(folio.Memory), book: Store(folio.Memory))
}

/// Move a memory store's clock forward.
fn at(store: Store(folio.Memory), now: Int) -> Store(folio.Memory) {
  let assert Ok(store) = runtime.at(store, now)
  store
}

/// Play the transport by hand for one orders command at a logical time,
/// and check the reply.
fn carry(
  both: Both,
  inv: Inventory,
  ord: Orders,
  id: String,
  command: contract.HoldCommand,
  now: Int,
  expect: folio.Outcome(orders.OrderStatus, orders.OrderRefusal),
) -> Both {
  let assert Ok(#(stock, book, outcome)) =
    bridge.command(
      at(both.stock, now),
      inv,
      at(both.book, now),
      ord,
      id,
      command,
    )
  let assert True = outcome == expect
    as { id <> ": " <> string.inspect(outcome) }
  Both(stock, book)
}

fn handoff(inv: Inventory, ord: Orders) -> Nil {
  let both =
    Both(
      stocked(inv, [#("A", 10), #("B", 5), #("C", 1)]),
      runtime.memory(ord.definition),
    )
  // An order whose second SKU is refused releases the first hold.
  let assert Ok(#(book, folio.Accepted(orders.Pending))) =
    runtime.submit(
      at(both.book, 1),
      "o2",
      ord.order,
      orders.PlaceOrder("o2", "ana", [#("A", 2), #("C", 5)], 100),
    )
  let assert Ok([t1, t2]) = runtime.ready(book, 10)
  let assert #("hold_commands", "hold_commands") = #(
    folio.destination(t1),
    folio.destination(t2),
  )
  let assert Error(error.Unbound("hold_commands")) = runtime.deliver(book, t1)
  let both = Both(..both, book:)
  let both =
    carry(
      both,
      inv,
      ord,
      "m1",
      Place("A", "o2", "o2", 2, 100),
      2,
      folio.Accepted(orders.Pending),
    )
  let both =
    carry(
      both,
      inv,
      ord,
      "m2",
      Place("C", "o2", "o2", 5, 100),
      2,
      folio.Accepted(orders.Failed),
    )
  let assert orders.Releasing = readback.line(both.book, ord, "o2", "A")
  let both =
    carry(
      both,
      inv,
      ord,
      "m3",
      Cancel("A", "o2"),
      3,
      folio.Accepted(orders.Failed),
    )
  // A lost acknowledgement: the first command is delivered again. Both
  // receivers return their recorded outcomes; nothing is held twice.
  let both =
    carry(
      both,
      inv,
      ord,
      "m1",
      Place("A", "o2", "o2", 2, 100),
      4,
      folio.Accepted(orders.Pending),
    )
  let assert orders.Released = readback.line(both.book, ord, "o2", "A")
  let assert orders.Refused = readback.line(both.book, ord, "o2", "C")
  let assert contract.Released = status(both.stock, inv, "A", "o2")
  let assert Ok(rows) = runtime.inspect(both.stock, inv.holds("C"))
  let assert [] = rows
  let assert #(10, 0, 0) = readback.within_stock(both.stock, inv, "A")

  // A hold lapses between the two confirmations; the late confirmation is
  // stale and the confirmed line is released.
  let assert Ok(#(book, folio.Accepted(orders.Pending))) =
    runtime.submit(
      at(both.book, 5),
      "o4",
      ord.order,
      orders.PlaceOrder("o4", "bia", [#("A", 1), #("B", 1)], 50),
    )
  let both = Both(..both, book:)
  let both =
    carry(
      both,
      inv,
      ord,
      "n1",
      Place("A", "o4", "o4", 1, 50),
      6,
      folio.Accepted(orders.Pending),
    )
  let both =
    carry(
      both,
      inv,
      ord,
      "n2",
      Place("B", "o4", "o4", 1, 50),
      6,
      folio.Accepted(orders.Confirming),
    )
  let both =
    carry(
      both,
      inv,
      ord,
      "n3",
      Confirm("A", "o4"),
      10,
      folio.Accepted(orders.Confirming),
    )
  let assert Ok([]) = runtime.ready(both.stock, 10)
  let both = Both(..both, stock: at(both.stock, 50))
  let assert Ok([deadline]) = runtime.ready(both.stock, 10)
  let assert Ok(#(stock, folio.Delivered("hold", expired))) =
    runtime.deliver(both.stock, deadline)
  let assert folio.Accepted(contract.Now(contract.Expired)) = held(expired)
  let assert Ok([event]) = runtime.ready(stock, 10)
  let assert "hold_events" = folio.destination(event)
  let assert Ok(#(book, folio.Accepted(orders.Failed))) =
    bridge.event(at(both.book, 50), ord, "e1", HoldLapsed("B", "o4", "o4"))
  let both = Both(stock, book)
  let both =
    carry(
      both,
      inv,
      ord,
      "n4",
      Confirm("B", "o4"),
      60,
      folio.Refused(orders.Stale("B")),
    )
  let both =
    carry(
      both,
      inv,
      ord,
      "n5",
      Cancel("A", "o4"),
      61,
      folio.Accepted(orders.Failed),
    )
  let assert orders.Failed = readback.order(both.book, ord, "o4").status
  let assert orders.Released = readback.line(both.book, ord, "o4", "A")
  let assert orders.Lapsed = readback.line(both.book, ord, "o4", "B")
  let assert contract.Released = status(both.stock, inv, "A", "o4")
  let assert #(10, 0, 0) = readback.within_stock(both.stock, inv, "A")
  let assert #(5, 0, 0) = readback.within_stock(both.stock, inv, "B")
  io.println(
    "memory: hand-carried handoff: refused second SKU released the first, redelivered command deduplicated, late confirmation after expiry was stale and the confirmed line released",
  )
}

pub fn main() -> Nil {
  let assert Ok(inv) = inventory.new("inventory")
  let assert Ok(ord) = orders.new("orders")
  fixed(inv)
  explored(inv)
  stuck_outlet(inv)
  handoff(inv, ord)
}
