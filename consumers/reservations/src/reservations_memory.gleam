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

import folio/codec
import folio/error
import folio/port.{type Memory}
import folio/runtime.{type Store}
import folio/simulation as sim
import gleam/dict.{type Dict}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, Some}
import gleam/string
import reservations/bridge
import reservations/contract.{
  Cancel, Confirm, Expire, HoldLapsed, Place, SetStock,
}
import reservations/inventory.{type Inventory, type Sku}
import reservations/orders.{type Orders, type View}
import reservations/readback
import reservations/scenario

/// What each context's memory store holds.
type Skus =
  Memory(Dict(String, Sku))

type Book =
  Memory(Dict(String, View))

fn sku(store: Store(Skus), id: String) -> Option(Sku) {
  dict.get(runtime.data(store), id) |> option.from_result
}

fn view(store: Store(Book), id: String) -> View {
  let assert Ok(view) = dict.get(runtime.data(store), id)
  view
}

fn stocked(inv: Inventory(Skus), levels: List(#(String, Int))) -> Store(Skus) {
  let empty = runtime.memory(inv.definition, dict.new()) |> runtime.checked
  list.fold(levels, empty, fn(s, level) {
    let assert Ok(#(s, runtime.Accepted(_))) =
      runtime.submit(
        s,
        "stock-" <> level.0,
        inv.stock,
        SetStock(level.0, level.1),
      )
    s
  })
}

fn status(store: Store(Skus), id: String, hold: String) {
  let assert Some(h) = readback.hold(sku(store, id), hold)
  h.status
}

/// A recorded outcome decoded with an address's own codecs.
fn typed(
  outcome: runtime.Outcome(String, String),
  answer: codec.Codec(a),
  refusal: codec.Codec(r),
) -> runtime.Outcome(a, r) {
  case outcome {
    runtime.Accepted(text) -> {
      let assert Ok(answer) = codec.decode(answer, text)
      runtime.Accepted(answer)
    }
    runtime.Refused(text) -> {
      let assert Ok(reason) = codec.decode(refusal, text)
      runtime.Refused(reason)
    }
    runtime.Owed -> runtime.Owed
    runtime.ReferenceViolation(table) -> runtime.ReferenceViolation(table)
    runtime.InvariantViolation(name) -> runtime.InvariantViolation(name)
  }
}

/// A hold outcome as a turn recorded it, decoded with the hold address's
/// own codecs.
fn held(
  outcome: runtime.Outcome(String, String),
) -> runtime.Outcome(contract.HoldAnswer, contract.HoldRefusal) {
  typed(outcome, contract.hold_answer(), contract.hold_refusal())
}

/// A recorded outcome of either inventory workflow, decoded with its
/// address's codecs and shown as its typed value.
fn shown(recorded: runtime.Recorded) -> String {
  case recorded.workflow {
    "hold" -> string.inspect(held(recorded.outcome))
    "stock" ->
      string.inspect(typed(
        recorded.outcome,
        contract.stock_answer(),
        contract.stock_refusal(),
      ))
    other -> panic as { "unexpected workflow " <> other }
  }
}

/// Answers, and the outcomes of delivered hold deadlines.
fn answers(run: sim.Run(Dict(String, Sku))) -> List(String) {
  list.filter_map(run.trace, fn(frame) {
    case frame.observation {
      sim.Answer(id, recorded) -> Ok(id <> " " <> shown(recorded))
      sim.Tentative(id, recorded) -> Ok(id <> " ~" <> shown(recorded))
      sim.Lost(id) -> Ok(id <> " lost")
      sim.Failed(fault) -> Ok("failed " <> string.inspect(fault))
      sim.Delivered(sim.Scheduled(workflow: "hold", ..), recorded) ->
        Ok("deadline " <> shown(recorded))
      sim.Advanced | sim.Delivered(_, _) -> Error(Nil)
    }
  })
}

fn fixed(inv: Inventory(Skus)) -> Nil {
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
    sim.Redeliver(0),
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
  let assert #(5, 5, 0) = readback.within_stock(sku(run.store, "A"))
  io.println(
    "memory: fixed inventory schedule (oversubscription refused, lost reply, confirm vs expiry both ways, duplicate deadline) replayed with identical trace",
  )
}

fn requests(inv: Inventory(Skus)) -> List(sim.Request(Dict(String, Sku))) {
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

fn explored(inv: Inventory(Skus)) -> Nil {
  let seeds =
    int.range(from: 0, to: 300, with: [], run: fn(acc, i) { [i, ..acc] })
  let start = stocked(inv, [#("A", 6)])
  let outcomes =
    list.fold(seeds, #(0, 0), fn(acc, seed) {
      let assert Ok(run) = sim.explore(start, requests(inv), seed, 80)
      let assert Ok(replay) = sim.run(start, run.schedule)
      let assert True = run.trace == replay.trace as int.to_string(seed)
      let _ = readback.within_stock(sku(run.store, "A"))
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
fn stuck_outlet(inv: Inventory(Skus)) -> Nil {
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
    sim.Frame(10, sim.Delivered(_, _), [sim.Scheduled(_, 10, "hold_events")]),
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
  Both(stock: Store(Skus), book: Store(Book))
}

/// Move a memory store's clock forward.
fn at(store: Store(Memory(db)), now: Int) -> Store(Memory(db)) {
  let assert Ok(store) = runtime.at(store, now)
  store
}

/// Play the transport by hand for one orders command at a logical time,
/// and check the reply.
fn carry(
  both: Both,
  inv: Inventory(Skus),
  ord: Orders(Book),
  id: String,
  command: contract.HoldCommand,
  now: Int,
  expect: runtime.Outcome(orders.OrderStatus, orders.OrderRefusal),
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

fn handoff(inv: Inventory(Skus), ord: Orders(Book)) -> Nil {
  let both =
    Both(
      stocked(inv, [#("A", 10), #("B", 5), #("C", 1)]),
      runtime.memory(ord.definition, dict.new()) |> runtime.checked,
    )
  // An order whose second SKU is refused releases the first hold.
  let assert Ok(#(book, runtime.Accepted(orders.Pending))) =
    runtime.submit(
      at(both.book, 1),
      "o2",
      ord.order,
      orders.PlaceOrder("o2", "ana", [#("A", 2), #("C", 5)], 100),
    )
  let assert Ok([t1, t2]) = runtime.ready(book, 10)
  let assert #("hold_commands", "hold_commands") = #(
    runtime.workflow(t1),
    runtime.workflow(t2),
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
      runtime.Accepted(orders.Pending),
    )
  let both =
    carry(
      both,
      inv,
      ord,
      "m2",
      Place("C", "o2", "o2", 5, 100),
      2,
      runtime.Accepted(orders.Failed),
    )
  let assert orders.Releasing = readback.line(view(both.book, "o2"), "A")
  let both =
    carry(
      both,
      inv,
      ord,
      "m3",
      Cancel("A", "o2"),
      3,
      runtime.Accepted(orders.Failed),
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
      runtime.Accepted(orders.Pending),
    )
  let assert orders.Released = readback.line(view(both.book, "o2"), "A")
  let assert orders.Refused = readback.line(view(both.book, "o2"), "C")
  let assert contract.Released = status(both.stock, "A", "o2")
  let assert Some(c) = sku(both.stock, "C")
  let assert True = dict.is_empty(c.holds)
  let assert #(10, 0, 0) = readback.within_stock(sku(both.stock, "A"))

  // A hold lapses between the two confirmations; the late confirmation is
  // stale and the confirmed line is released.
  let assert Ok(#(book, runtime.Accepted(orders.Pending))) =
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
      runtime.Accepted(orders.Pending),
    )
  let both =
    carry(
      both,
      inv,
      ord,
      "n2",
      Place("B", "o4", "o4", 1, 50),
      6,
      runtime.Accepted(orders.Confirming),
    )
  let both =
    carry(
      both,
      inv,
      ord,
      "n3",
      Confirm("A", "o4"),
      10,
      runtime.Accepted(orders.Confirming),
    )
  let assert Ok([]) = runtime.ready(both.stock, 10)
  let both = Both(..both, stock: at(both.stock, 50))
  let assert Ok([deadline]) = runtime.ready(both.stock, 10)
  let assert Ok(#(stock, runtime.Recorded("hold", expired))) =
    runtime.deliver(both.stock, deadline)
  let assert runtime.Accepted(contract.Now(contract.Expired)) = held(expired)
  // What the expiry saved, not only what it answered.
  let assert contract.Expired = status(stock, "B", "o4")
  let assert Ok([event]) = runtime.ready(stock, 10)
  let assert "hold_events" = runtime.workflow(event)
  let assert Ok(#(book, runtime.Accepted(orders.Failed))) =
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
      runtime.Refused(orders.Stale("B")),
    )
  let both =
    carry(
      both,
      inv,
      ord,
      "n5",
      Cancel("A", "o4"),
      61,
      runtime.Accepted(orders.Failed),
    )
  let assert orders.Failed = readback.order(view(both.book, "o4")).status
  let assert orders.Released = readback.line(view(both.book, "o4"), "A")
  let assert orders.Lapsed = readback.line(view(both.book, "o4"), "B")
  let assert contract.Released = status(both.stock, "A", "o4")
  let assert contract.Expired = status(both.stock, "B", "o4")
  let assert #(10, 0, 0) = readback.within_stock(sku(both.stock, "A"))
  let assert #(5, 0, 0) = readback.within_stock(sku(both.stock, "B"))
  io.println(
    "memory: hand-carried handoff: refused second SKU released the first, redelivered command deduplicated, late confirmation after expiry was stale and the confirmed line released",
  )
}

pub fn main() -> Nil {
  let assert Ok(inv) = inventory.new(inventory.memory())
  let assert Ok(ord) = orders.new(orders.memory())
  scenario.holds(stocked(inv, []), inv, sku)
  scenario.placing(
    runtime.memory(ord.definition, dict.new()) |> runtime.checked,
    ord,
    view,
  )
  io.println(
    "memory: one scenario of stock, hold and order commands gave the answers and the state it gives on PostgreSQL",
  )
  fixed(inv)
  explored(inv)
  stuck_outlet(inv)
  handoff(inv, ord)
}
