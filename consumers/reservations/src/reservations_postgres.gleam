//// PostgreSQL entry point: `FOLIO_SOCKET=<dir> gleam run -m
//// reservations_postgres` (see run.sh).
////
//// Inventory and orders live in two databases of one cluster, each with
//// its own pool, definition and store and only its own schema, as two
//// independently deployed services would. The stores are checked: after each
//// `save` a turn loads again what it saved. Supervised runtimes deliver
//// deadlines and outlet messages; the outlet receivers are `reservations/bridge` plus
//// fault injection (lost acknowledgements, a receiver that is not ready).

import folio/error.{type Fault}
import folio/port
import folio/runtime.{type Store}
import gleam/bool
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import pog
import reservations/bridge
import reservations/contract.{
  type HoldCommand, type HoldEvent, Cancel, Confirm, Place, SetStock,
}
import reservations/inventory.{type Inventory, type Sku}
import reservations/orders.{type Orders, type View}
import reservations/readback
import reservations/scenario

@external(erlang, "reservations_ffi", "socket")
fn socket() -> String

@external(erlang, "reservations_ffi", "counters")
fn counters() -> Nil

@external(erlang, "reservations_ffi", "bump")
fn bump(key: String) -> Int

@external(erlang, "reservations_ffi", "count")
fn count(key: String) -> Int

@external(erlang, "reservations_ffi", "remember")
fn remember(key: String, value: String) -> String

fn note(key: String) -> Nil {
  let _ = bump(key)
  Nil
}

fn pool(name: String, database: String) -> process.Name(pog.Message) {
  let assert True = socket() != "" as "FOLIO_SOCKET is not set"
  let name = process.new_name(name)
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.user("folio_test")
    |> pog.database(database)
    |> pog.host(socket())
    |> pog.port(5432)
    |> pog.pool_size(16)
    |> pog.start
  name
}

/// Both services as the receivers see them, stores without sinks, and the
/// pools the application's own queries read through.
type World {
  World(
    stock_pool: process.Name(pog.Message),
    book_pool: process.Name(pog.Message),
    inv: Inventory(port.Postgres),
    ord: Orders(port.Postgres),
    stock: Store(port.Postgres),
    book: Store(port.Postgres),
  )
}

/// Open both services as a deployed node does: the migrations have run.
fn open(
  stock_pool: process.Name(pog.Message),
  book_pool: process.Name(pog.Message),
) -> World {
  let assert Ok(inv) = inventory.new(inventory.postgres())
  let assert Ok(ord) = orders.new(orders.postgres())
  let assert Ok(stock) = runtime.open(inv.definition, stock_pool)
  let assert Ok(book) = runtime.open(ord.definition, book_pool)
  World(
    stock_pool:,
    book_pool:,
    inv:,
    ord:,
    stock: runtime.checked(stock),
    book: runtime.checked(book),
  )
}

fn sku(w: World, id: String) -> Option(Sku) {
  let assert Ok(sku) = inventory.stored(w.stock_pool, id)
  sku
}

fn view(w: World, id: String) -> View {
  let assert Ok(view) = orders.stored(w.book_pool, id)
  view
}

/// The rule for one SKU, and for every SKU that the counter a placement
/// reads is the sum of the holds.
fn within_stock(w: World, id: String) -> #(Int, Int, Int) {
  let assert Ok([]) = inventory.audit(w.stock_pool)
  readback.within_stock(sku(w, id))
}

fn now(w: World) -> Int {
  let assert Ok(t) = runtime.now(w.stock)
  t
}

// --- receivers ---------------------------------------------------------

/// What a destination's fault means for the sender. A busy or unsure
/// destination is retried later; anything else, including a handle that no
/// longer matches its schema, is rejected and counted towards quarantine.
fn declined(fault: Fault) -> error.Declined {
  case fault {
    error.Busy | error.Uncertain -> error.RetryLater(string.inspect(fault))
    _ -> error.Rejected(string.inspect(fault))
  }
}

/// The acknowledgement is lost once, after the receiver committed.
fn lose_once(
  when: Bool,
  key: String,
  next: fn() -> Result(Nil, error.Declined),
) -> Result(Nil, error.Declined) {
  case when {
    False -> next()
    True ->
      case bump("lose:" <> key) {
        1 -> {
          note("lost-acks")
          Error(error.RetryLater("acknowledgement lost"))
        }
        2 -> {
          note("recovered")
          next()
        }
        _ -> next()
      }
  }
}

/// Some receivers are not ready yet; they ask to be called later.
fn ready(w: World, command: HoldCommand, now: Int) -> Bool {
  case command {
    // Hold the second confirmation of o4 until orders knows that its hold
    // lapsed, and that of o7 only until the hold has lapsed.
    Confirm("B", "o4") -> order_failed(w, "o4")
    Confirm("D", "o7") -> hold_status(w, "D", "o7") == Some(contract.Expired)
    // Deliver o5's hold request only after the order's expiry time.
    Place("A", "o5", ..) -> now >= readback.order(view(w, "o5")).expires_at
    // Deliver o6's first hold request only after the order failed.
    Place("B", "o6", ..) -> order_failed(w, "o6")
    _ -> True
  }
}

fn order_failed(w: World, id: String) -> Bool {
  readback.order(view(w, id)).status == orders.Failed
}

/// A reply that found its line settled already.
fn note_stale(
  outcome: runtime.Outcome(a, orders.OrderRefusal),
  reply: String,
  id: String,
) -> Nil {
  case outcome {
    runtime.Refused(orders.Stale(sku)) ->
      note("stale " <> reply <> ":" <> id <> ":" <> sku)
    _ -> Nil
  }
}

fn command_sink(
  w: World,
  id: String,
  command: HoldCommand,
  now: Int,
) -> Result(Nil, error.Declined) {
  case ready(w, command, now) {
    False -> Error(error.RetryLater("not ready"))
    True -> {
      use #(_, outcome) <- result.try(
        runtime.submit(w.stock, id, w.inv.hold, command)
        |> result.map_error(declined),
      )
      // A redelivery must see exactly the outcome first recorded.
      let seen = string.inspect(outcome)
      case remember(id, seen) == seen {
        True -> Nil
        False -> note("mismatch")
      }
      let is_place = case command {
        Place(..) -> True
        _ -> False
      }
      use <- lose_once(command.hold == "o3" && is_place, "inventory:" <> id)
      use reply <- result.try(
        bridge.reply(command, outcome) |> result.map_error(declined),
      )
      use #(_, answered) <- result.try(
        runtime.submit(
          w.book,
          bridge.reply_id(id),
          w.ord.order,
          orders.Reply(command.hold, command.sku, reply),
        )
        |> result.map_error(declined),
      )
      note_stale(answered, "answer", command.hold)
      use <- lose_once(command.hold == "o3" && !is_place, "orders:" <> id)
      Ok(Nil)
    }
  }
}

fn event_sink(
  w: World,
  id: String,
  event: HoldEvent,
) -> Result(Nil, error.Declined) {
  // Hold the event of o7 until the late confirmation has failed the order.
  use <- bool.guard(
    event.reference == "o7" && !order_failed(w, "o7"),
    Error(error.RetryLater("not ready")),
  )
  use #(_, outcome) <- result.try(
    bridge.event(w.book, w.ord, id, event) |> result.map_error(declined),
  )
  let seen = string.inspect(outcome)
  case remember(id, seen) == seen {
    True -> Nil
    False -> note("mismatch")
  }
  note_stale(outcome, "event", event.reference)
  note("lapsed:" <> event.reference <> ":" <> event.sku)
  use <- lose_once(event.reference == "o4", "event:" <> id)
  Ok(Nil)
}

fn observe(event: runtime.Event) -> Nil {
  case event {
    runtime.Delayed(_, workflow, error.Unacknowledged(error.RetryLater(why))) ->
      note("retry:" <> workflow <> ":" <> why)
    runtime.Delayed(_, workflow, fault) ->
      note("delayed:" <> workflow <> ":" <> string.inspect(fault))
    runtime.Unavailable(fault) -> note("unavailable:" <> string.inspect(fault))
    runtime.Processed(..) -> Nil
    runtime.Dropped(n) -> note("dropped:" <> int.to_string(n))
  }
}

// --- helpers -----------------------------------------------------------

fn until(label: String, probe: fn() -> Bool, left: Int) -> Nil {
  case probe() {
    True -> Nil
    False ->
      case left <= 0 {
        True -> panic as { "timed out waiting for " <> label }
        False -> {
          process.sleep(20)
          until(label, probe, left - 20)
        }
      }
  }
}

fn redeliver(
  work: fn() -> Result(a, Fault),
  attempts: Int,
) -> Result(a, Fault) {
  case work() {
    Error(error.Busy) | Error(error.Uncertain) if attempts < 100 -> {
      note("caller-redeliveries")
      process.sleep(1 + int.random(5 + attempts))
      redeliver(work, attempts + 1)
    }
    other -> other
  }
}

fn concurrently(jobs: List(fn() -> a)) -> List(a) {
  list.map(jobs, fn(job) {
    let reply = process.new_subject()
    process.spawn(fn() { process.send(reply, job()) })
    reply
  })
  |> list.map(fn(reply) {
    let assert Ok(value) = process.receive(reply, 120_000)
    value
  })
}

fn hold_outcome(
  w: World,
  id: String,
  command: HoldCommand,
) -> runtime.Outcome(contract.HoldAnswer, contract.HoldRefusal) {
  case redeliver(fn() { runtime.submit(w.stock, id, w.inv.hold, command) }, 0) {
    Ok(#(_, outcome)) -> outcome
    Error(fault) -> panic as { id <> " faulted: " <> string.inspect(fault) }
  }
}

fn set_stock(w: World, sku: String, level: Int) -> Nil {
  let assert Ok(#(_, runtime.Accepted(_))) =
    runtime.submit(w.stock, "stock-" <> sku, w.inv.stock, SetStock(sku, level))
  Nil
}

fn place_order(
  w: World,
  id: String,
  lines: List(#(String, Int)),
  ttl: Int,
) -> Nil {
  let t = now(w)
  let assert Ok(#(_, runtime.Accepted(orders.Pending))) =
    runtime.submit(
      w.book,
      id,
      w.ord.order,
      orders.PlaceOrder(id, "customer-" <> id, lines, t + ttl),
    )
  Nil
}

fn status_is(w: World, id: String, status: orders.OrderStatus) -> fn() -> Bool {
  fn() { readback.order(view(w, id)).status == status }
}

fn settled(w: World, id: String) -> fn() -> Bool {
  fn() {
    list.all(view(w, id).lines, fn(row) {
      case { row.1 }.status {
        orders.Requested | orders.Held | orders.Releasing -> False
        _ -> True
      }
    })
  }
}

fn hold_status(
  w: World,
  on: String,
  id: String,
) -> Option(contract.HoldStatus) {
  option.map(readback.hold(sku(w, on), id), fn(h) { h.status })
}

// --- scenarios ---------------------------------------------------------

fn happy(w: World) -> Nil {
  place_order(w, "o1", [#("A", 3), #("B", 2)], 60_000)
  until("o1 complete", status_is(w, "o1", orders.Complete), 20_000)
  let assert orders.Confirmed = readback.line(view(w, "o1"), "A")
  let assert orders.Confirmed = readback.line(view(w, "o1"), "B")
  let assert Some(contract.Confirmed) = hold_status(w, "A", "o1")
  let assert Some(contract.Confirmed) = hold_status(w, "B", "o1")
  io.println(
    "postgres: an order for two SKUs was held and confirmed in inventory through the outlets",
  )
}

fn refused_second(w: World) -> Nil {
  place_order(w, "o2", [#("A", 2), #("C", 5)], 60_000)
  until("o2 failed", status_is(w, "o2", orders.Failed), 20_000)
  until("o2 settled", settled(w, "o2"), 20_000)
  let assert orders.Released = readback.line(view(w, "o2"), "A")
  let assert orders.Refused = readback.line(view(w, "o2"), "C")
  let assert Some(contract.Released) = hold_status(w, "A", "o2")
  let assert None = hold_status(w, "C", "o2")
  let assert #(10, 3, 0) = within_stock(w, "A")
  io.println(
    "postgres: an order whose second SKU was refused released its first hold (compensation)",
  )
}

fn lost_acks(w: World) -> Nil {
  place_order(w, "o3", [#("A", 1), #("B", 1)], 60_000)
  until("o3 complete", status_is(w, "o3", orders.Complete), 20_000)
  until("o3 acks recovered", fn() { count("recovered") >= 4 }, 20_000)
  let assert Some(contract.Confirmed) = hold_status(w, "A", "o3")
  let assert Some(contract.Confirmed) = hold_status(w, "B", "o3")
  // A second hold for the same order would have been refused HoldExists
  // and failed the order; deduplication by message ID prevented it.
  let assert #(10, 4, 0) = within_stock(w, "A")
  let assert #(5, 3, 0) = within_stock(w, "B")
  io.println(
    "postgres: lost acknowledgements after the receiver committed (inventory and orders side) were redelivered under the same ID; each returned its recorded outcome and nothing was held twice",
  )
}

/// o4 and o7: a hold lapses between the two confirmations. Orders learns it
/// from inventory's event and from the answer to the late confirmation, which
/// come in either order: the event first for o4, the answer first for o7. The
/// first fails the order and the second changes nothing. o5: a hold request is
/// delivered after the order's expiry. o6: a grant arrives after the order
/// already failed. All four run at once.
fn late(w: World) -> Nil {
  set_stock(w, "D", 1)
  place_order(w, "o4", [#("A", 1), #("B", 1)], 1500)
  place_order(w, "o7", [#("A", 1), #("D", 1)], 1500)
  place_order(w, "o5", [#("A", 1)], 300)
  place_order(w, "o6", [#("B", 1), #("C", 5)], 60_000)
  list.each([#("o4", "B", "answer"), #("o7", "D", "event")], fn(lapsed) {
    let #(id, on, second) = lapsed
    until(id <> " failed", status_is(w, id, orders.Failed), 20_000)
    until(id <> " settled", settled(w, id), 20_000)
    let stale = "stale " <> second <> ":" <> id <> ":" <> on
    until(stale, fn() { count(stale) >= 1 }, 20_000)
    let assert orders.Released = readback.line(view(w, id), "A")
    let assert orders.Lapsed = readback.line(view(w, id), on)
    let assert Some(contract.Released) = hold_status(w, "A", id)
    let assert Some(contract.Expired) = hold_status(w, on, id)
  })
  io.println(
    "postgres: a hold lapsed between confirmations; whether its event (once, despite a lost ack) or the refused confirmation reached orders first, the confirmed line was released and the second was answered stale",
  )
  until("o5 failed", status_is(w, "o5", orders.Failed), 20_000)
  let assert orders.Refused = readback.line(view(w, "o5"), "A")
  let assert None = hold_status(w, "A", "o5")
  io.println(
    "postgres: a hold request delivered after its expiry was refused and the order failed",
  )
  until("o6 settled", settled(w, "o6"), 20_000)
  let assert orders.Failed = readback.order(view(w, "o6")).status
  let assert orders.Released = readback.line(view(w, "o6"), "B")
  let assert orders.Refused = readback.line(view(w, "o6"), "C")
  let assert Some(contract.Released) = hold_status(w, "B", "o6")
  io.println(
    "postgres: a grant that arrived after its order failed was released at once",
  )
}

type Kind {
  Placed(Int)
  Over
  Confirmed
  Released
  Stocked
  BelowStock
  Balanced
  Other(String)
}

fn kind(
  outcome: runtime.Outcome(contract.HoldAnswer, contract.HoldRefusal),
  quantity: Int,
) -> Kind {
  case outcome {
    runtime.Accepted(contract.Placed(_)) -> Placed(quantity)
    runtime.Refused(contract.Oversubscribed(q, a)) if q > a -> Over
    runtime.Accepted(contract.Now(contract.Confirmed)) -> Confirmed
    runtime.Accepted(contract.Now(contract.Released)) -> Released
    other -> Other(string.inspect(other))
  }
}

fn placed(kinds: List(Kind)) -> Int {
  int.sum(
    list.map(kinds, fn(k) {
      case k {
        Placed(q) -> q
        _ -> 0
      }
    }),
  )
}

/// Many holds on one SKU from different instances at once. Each placement
/// reads what is left on the SKU's row and then moves its counter: only the
/// serializable turn keeps two that each fit from both taking the last unit.
fn hot(w: World) -> Nil {
  set_stock(w, "HOT", 40)
  let t = now(w)
  let n = 96
  let jobs =
    int.range(from: 0, to: n, with: [], run: fn(acc, i) {
      let q = 1 + i % 3
      let id = "hot-" <> int.to_string(i)
      [
        fn() {
          #(
            id,
            kind(hold_outcome(w, id, Place("HOT", id, "", q, t + 600_000)), q),
          )
        },
        ..acc
      ]
    })
  let first = concurrently(jobs)
  let kinds = list.map(first, fn(r) { r.1 })
  let accepted = placed(kinds)
  let over = list.count(kinds, fn(k) { k == Over })
  let assert True =
    accepted <= 40
    && over
    + list.count(kinds, fn(k) {
      case k {
        Placed(_) -> True
        _ -> False
      }
    })
    == n
    as string.inspect(kinds)
  let assert #(40, 0, held) = within_stock(w, "HOT")
  let assert True = held == accepted
  io.println(
    "postgres: "
    <> int.to_string(n)
    <> " concurrent holds on one SKU of stock 40 -> placed quantity "
    <> int.to_string(accepted)
    <> ", "
    <> int.to_string(over)
    <> " refused Oversubscribed, durable held total "
    <> int.to_string(held)
    <> ", caller redeliveries after Busy "
    <> int.to_string(count("caller-redeliveries")),
  )
  // Mixed race: confirmations, cancellations, new holds and stock changes.
  let holders =
    list.filter_map(first, fn(r) {
      case r.1 {
        Placed(_) -> Ok(r.0)
        _ -> Error(Nil)
      }
    })
  let t2 = now(w)
  let confirms =
    list.index_map(holders, fn(h, i) { #(h, i) })
    |> list.filter_map(fn(p) {
      case p.1 % 4 {
        0 | 2 ->
          Ok(fn() {
            kind(hold_outcome(w, "hc-" <> p.0, Confirm("HOT", p.0)), 0)
          })
        1 ->
          Ok(fn() { kind(hold_outcome(w, "hx-" <> p.0, Cancel("HOT", p.0)), 0) })
        _ -> Error(Nil)
      }
    })
  let more =
    int.range(from: 0, to: 32, with: [], run: fn(acc, i) {
      let q = 1 + i % 3
      let id = "hot2-" <> int.to_string(i)
      [
        fn() {
          kind(hold_outcome(w, id, Place("HOT", id, "", q, t2 + 600_000)), q)
        },
        ..acc
      ]
    })
  let levels =
    list.map([10, 20, 30, 35, 45, 50, 25, 15], fn(level) {
      fn() {
        let id = "hs-" <> int.to_string(level)
        case
          redeliver(
            fn() {
              runtime.submit(w.stock, id, w.inv.stock, SetStock("HOT", level))
            },
            0,
          )
        {
          Ok(#(_, runtime.Accepted(_))) -> Stocked
          Ok(#(_, runtime.Refused(contract.BelowConfirmed(_))))
          | Ok(#(_, runtime.Refused(contract.BelowCommitted(_)))) -> BelowStock
          other -> Other(string.inspect(other))
        }
      }
    })
  // The audit reads one moment, so it holds while turns move the counter.
  let audits =
    list.repeat(
      fn() {
        let found =
          list.repeat(Nil, 10)
          |> list.map(fn(_) { inventory.audit(w.stock_pool) })
        case list.all(found, fn(f) { f == Ok([]) }) {
          True -> Balanced
          False -> Other(string.inspect(found))
        }
      },
      4,
    )
  let mixed = concurrently(list.flatten([confirms, more, levels, audits]))
  let assert [] =
    list.filter(mixed, fn(k) {
      case k {
        Other(_) -> True
        _ -> False
      }
    })
  let #(stock, confirmed, held) = within_stock(w, "HOT")
  io.println(
    "postgres: mixed race of "
    <> int.to_string(list.length(mixed) - list.length(audits))
    <> " confirmations, cancellations, holds and stock changes on one SKU -> confirmed "
    <> int.to_string(list.count(mixed, fn(k) { k == Confirmed }))
    <> ", released "
    <> int.to_string(list.count(mixed, fn(k) { k == Released }))
    <> ", new quantity "
    <> int.to_string(placed(mixed))
    <> ", stock changes "
    <> int.to_string(list.count(mixed, fn(k) { k == Stocked }))
    <> " applied / "
    <> int.to_string(list.count(mixed, fn(k) { k == BelowStock }))
    <> " refused; final stock "
    <> int.to_string(stock)
    <> " >= confirmed "
    <> int.to_string(confirmed)
    <> " + held "
    <> int.to_string(held)
    <> ", and 40 audits meanwhile found the counter equal to the holds",
  )
}

/// Confirmations submitted at the edge of expiry race the deadline the
/// runtime delivers. Each hold must end with exactly one winner. The
/// database stamps each confirmation, so one that lands after the expiry
/// time but before the deadline is delivered is refused as lapsed and the
/// deadline then expires the hold: a loss like the one the deadline wins.
fn race(w: World) -> Nil {
  set_stock(w, "RACE", 100)
  let n = 30
  let e = now(w) + 1500
  let ids =
    int.range(from: 0, to: n, with: [], run: fn(acc, i) {
      ["r" <> int.to_string(i), ..acc]
    })
  let placed =
    concurrently(
      list.map(ids, fn(id) {
        fn() { hold_outcome(w, "rp-" <> id, Place("RACE", id, "", 1, e)) }
      }),
    )
  let assert True =
    list.all(placed, fn(o) {
      case o {
        runtime.Accepted(_) -> True
        _ -> False
      }
    })
  let wait = e - now(w) - 25
  case wait > 0 {
    True -> process.sleep(wait)
    False -> Nil
  }
  let confirms =
    concurrently(
      list.map(ids, fn(id) {
        fn() {
          process.sleep(int.random(50))
          #(id, hold_outcome(w, "rc-" <> id, Confirm("RACE", id)))
        }
      }),
    )
  until(
    "race settled",
    fn() {
      let assert Some(race) = sku(w, "RACE")
      list.all(dict.values(race.holds), fn(h) { h.status != contract.Held })
    },
    20_000,
  )
  let #(won, lost) =
    list.fold(confirms, #(0, 0), fn(acc, pair) {
      let #(id, outcome) = pair
      case outcome, hold_status(w, "RACE", id) {
        runtime.Accepted(_), Some(contract.Confirmed) -> #(acc.0 + 1, acc.1)
        runtime.Refused(contract.NotHeld(contract.Expired)),
          Some(contract.Expired)
        | runtime.Refused(contract.Lapsed), Some(contract.Expired)
        -> #(acc.0, acc.1 + 1)
        other, status ->
          panic as {
            id <> " has two winners: " <> string.inspect(#(other, status))
          }
      }
    })
  let assert #(100, confirmed, 0) = within_stock(w, "RACE")
  let assert True = confirmed == won
  io.println(
    "postgres: "
    <> int.to_string(n)
    <> " confirmations raced the delivered expiry deadline -> "
    <> int.to_string(won)
    <> " confirmed, "
    <> int.to_string(lost)
    <> " expired, exactly one winner per hold",
  )
}

/// Fresh definitions open the same schemas; every fact is read back.
fn durable(before: World) -> Nil {
  let w = open(before.stock_pool, before.book_pool)
  let expect = [
    #("o1", orders.Complete, [
      #("A", orders.Confirmed, Some(contract.Confirmed)),
      #("B", orders.Confirmed, Some(contract.Confirmed)),
    ]),
    #("o2", orders.Failed, [
      #("A", orders.Released, Some(contract.Released)),
      #("C", orders.Refused, None),
    ]),
    #("o3", orders.Complete, [
      #("A", orders.Confirmed, Some(contract.Confirmed)),
      #("B", orders.Confirmed, Some(contract.Confirmed)),
    ]),
    #("o4", orders.Failed, [
      #("A", orders.Released, Some(contract.Released)),
      #("B", orders.Lapsed, Some(contract.Expired)),
    ]),
    #("o5", orders.Failed, [#("A", orders.Refused, None)]),
    #("o6", orders.Failed, [
      #("B", orders.Released, Some(contract.Released)),
      #("C", orders.Refused, None),
    ]),
  ]
  list.each(expect, fn(order) {
    let #(id, status, lines) = order
    let assert True = readback.order(view(w, id)).status == status as id
    list.each(lines, fn(l) {
      let assert True = readback.line(view(w, id), l.0) == l.1 as { id <> l.0 }
      let assert True = hold_status(w, l.0, id) == l.2 as { id <> l.0 }
    })
  })
  let assert #(10, 4, 0) = within_stock(w, "A")
  let assert #(5, 3, 0) = within_stock(w, "B")
  let assert #(1, 0, 0) = within_stock(w, "C")
  let _ = within_stock(w, "HOT")
  let _ = within_stock(w, "RACE")
  until(
    "nothing due",
    fn() {
      case runtime.backlog(w.stock), runtime.backlog(w.book) {
        Ok(a), Ok(b) -> a.due + a.paused + b.due + b.paused == 0
        _, _ -> False
      }
    },
    20_000,
  )
  let assert Ok([]) = runtime.quarantined(w.stock, 10)
  let assert Ok([]) = runtime.quarantined(w.book, 10)
  let assert Ok(runtime.Reproduced) = runtime.replay(w.book, "o1")
  let assert Ok(runtime.Reproduced) = runtime.replay(w.stock, "hot-0")
  io.println(
    "postgres: reopened from fresh definitions, every order, line and hold read back as expected; no SKU oversubscribed; nothing due or quarantined; recorded decisions replayed",
  )
}

pub fn main() -> Nil {
  counters()
  let w =
    open(pool("inventory_pool", "inventory"), pool("orders_pool", "orders"))
  // Before the workers start: they would answer the order's messages.
  scenario.holds(w.stock, w.inv, fn(_, id) { sku(w, id) })
  scenario.placing(w.book, w.ord, fn(_, id) { view(w, id) })
  io.println(
    "postgres: one scenario of stock, hold and order commands gave the answers and the state it gives in memory",
  )
  let assert Ok(stock_rt) =
    runtime.connect(w.stock, w.inv.events, fn(id, event, _) {
      event_sink(w, id, event)
    })
  let assert Ok(book_rt) =
    runtime.connect(w.book, w.ord.commands, fn(id, command, t) {
      command_sink(w, id, command, t)
    })
  let assert Ok(_) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(stock_rt, 10, observe))
    |> supervisor.add(runtime.supervised(stock_rt, 10, observe))
    |> supervisor.add(runtime.supervised(book_rt, 10, observe))
    |> supervisor.add(runtime.supervised(book_rt, 10, observe))
    |> supervisor.start
  io.println(
    "postgres: inventory and orders opened in separate databases that Cigogne had migrated, each with two supervised runtime workers",
  )
  set_stock(w, "A", 10)
  set_stock(w, "B", 5)
  set_stock(w, "C", 1)
  happy(w)
  refused_second(w)
  lost_acks(w)
  late(w)
  let assert 0 = count("mismatch")
  let assert True = count("lost-acks") == count("recovered")
  io.println(
    "postgres: "
    <> int.to_string(count("lost-acks"))
    <> " lost acknowledgements, all redelivered with the recorded outcome; "
    <> int.to_string(count("retry:hold_commands:not ready"))
    <> " deliveries deferred while a receiver was not ready",
  )
  hot(w)
  race(w)
  durable(w)
}
