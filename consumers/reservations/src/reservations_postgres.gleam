//// PostgreSQL entry point: `SHIRE_SOCKET=<dir> gleam run -m
//// reservations_postgres` (see run.sh).
////
//// Inventory and orders live in two databases of one cluster, each with
//// its own pool, definition and store and only its own schema, as two
//// independently deployed services would. The stores are checked: after each
//// `save` a turn loads again what it saved. Supervised runtimes deliver
//// deadlines, and outlet messages over the links of `reservations/bridge`. The
//// faults are the databases' own: a turn that may not commit yet stands for a
//// receiver that is not ready, or for an acknowledgement that is lost.

import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import gleam/time/duration
import pog
import reservations/bridge
import reservations/contract.{type HoldCommand, Cancel, Confirm, Place, SetStock}
import reservations/inventory.{type Inventory, type Sku}
import reservations/moment
import reservations/orders.{type Orders, type View, View}
import reservations/readback
import reservations/scenario
import shire/codec.{type Codec}
import shire/conformance
import shire/context
import shire/error.{type Fault}
import shire/port
import shire/runtime.{type Store}
import shire/telemetry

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
  let assert True = socket() != "" as "SHIRE_SOCKET is not set"
  let name = process.new_name(name)
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.user("shire_test")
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
  let assert Ok(sku) = inventory.stored(w.stock, id)
  sku
}

fn view(w: World, id: String) -> View {
  let assert Ok(view) = orders.stored(w.book, id)
  view
}

/// The rule for one SKU, and for every SKU that the counter a placement
/// reads is the sum of the holds.
fn within_stock(w: World, id: String) -> #(Int, Int, Int) {
  let assert Ok([]) = inventory.audit(w.stock)
  readback.within_stock(sku(w, id))
}

fn now(w: World) -> Int {
  let assert Ok(t) = runtime.now(w.stock)
  moment.unix(t)
}

// --- faults ------------------------------------------------------------

/// What PostgreSQL reports of a turn that `stop` keeps from committing. The
/// class says that a resource is short, so a later attempt may succeed.
const stopped = "53400"

/// Let each database refuse the receipts of the commands that `stop` names.
fn stoppable(pool: process.Name(pog.Message), context: String) -> Nil {
  execute(pool, "CREATE TABLE public.stopped (command text PRIMARY KEY)", [])
  execute(
    pool,
    "CREATE FUNCTION public.refuse_stopped() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
      IF EXISTS (SELECT FROM public.stopped s WHERE s.command = NEW.command) THEN
        RAISE EXCEPTION 'stopped' USING ERRCODE = '"
      <> stopped
      <> "';
      END IF;
      RETURN NEW;
    END $$",
    [],
  )
  execute(
    pool,
    "CREATE TRIGGER refuse_stopped BEFORE INSERT ON "
      <> context
      <> ".shire_journal FOR EACH ROW EXECUTE FUNCTION public.refuse_stopped()",
    [],
  )
}

fn unstoppable(pool: process.Name(pog.Message), context: String) -> Nil {
  execute(
    pool,
    "DROP TRIGGER refuse_stopped ON " <> context <> ".shire_journal",
    [],
  )
}

fn execute(
  pool: process.Name(pog.Message),
  sql: String,
  values: List(String),
) -> Nil {
  let assert Ok(_) =
    list.fold(values, pog.query(sql), fn(query, value) {
      pog.parameter(query, pog.text(value))
    })
    |> pog.execute(pog.named_connection(pool))
    as sql
  Nil
}

/// A command as one context's journal has it: its own, or one that its outlet
/// published and that it records as delivered.
type Stop {
  Stop(pool: process.Name(pog.Message), command: String)
}

fn at_inventory(w: World, command: HoldCommand) -> Stop {
  Stop(w.stock_pool, written(contract.hold_command(), command))
}

fn at_orders(
  w: World,
  id: String,
  sku: String,
  reply: orders.HoldReply,
) -> Stop {
  Stop(
    w.book_pool,
    written(orders.order_command(), orders.Reply(id, sku, reply)),
  )
}

/// Orders has the reply and cannot record that its command is delivered.
fn command_done(w: World, command: HoldCommand) -> Stop {
  Stop(w.book_pool, written(contract.hold_command(), command))
}

fn written(codec: Codec(a), value: a) -> String {
  let assert Ok(text) = codec.encode(codec, value)
  text
}

fn stop(stop: Stop) -> Nil {
  execute(stop.pool, "INSERT INTO public.stopped (command) VALUES ($1)", [
    stop.command,
  ])
}

fn go(stop: Stop) -> Nil {
  execute(stop.pool, "DELETE FROM public.stopped WHERE command = $1", [
    stop.command,
  ])
}

// --- what the workers report -------------------------------------------

/// The receipt that a delivery left in the other context, and that of the
/// reply to it.
fn receipts(
  w: World,
  id: String,
) -> #(Option(runtime.Audit), Option(runtime.Audit)) {
  let audit = fn(store, id) {
    let assert Ok(audit) = runtime.audit(store, id)
    audit
  }
  let id = "shire:orders:" <> id
  #(audit(w.stock, id), audit(w.book, id <> ":reply"))
}

/// A delivery done again must find exactly what the first one recorded.
fn same_receipts(
  id: String,
  receipts: #(Option(runtime.Audit), Option(runtime.Audit)),
) -> Nil {
  let same = fn(name, receipt) {
    case receipt {
      None -> Nil
      Some(_) -> {
        let seen = string.inspect(receipt)
        case remember(name <> id, seen) == seen {
          True -> Nil
          False -> note("mismatch")
        }
      }
    }
  }
  same("there ", receipts.0)
  same("back ", receipts.1)
}

fn observe(w: World, event: telemetry.Event) -> Nil {
  let lost = telemetry.Failed("storage " <> stopped)
  case event {
    // The sender's own commit failed after the other side's.
    telemetry.Called(
      call: telemetry.Deliver("hold_commands", id, _),
      ending:,
      ..,
    )
      if ending == lost
    -> {
      let receipts = receipts(w, id)
      let assert Some(_) = receipts.0
      same_receipts(id, receipts)
      case bump("lost:" <> id) {
        1 -> note("lost-acks")
        _ -> Nil
      }
    }
    telemetry.Called(call: telemetry.Deliver(workflow, id, _), ending:, ..) ->
      ended(w, workflow, id, ending)
    // Why the other side of a link did not take a command is in its own call.
    telemetry.Called(
      context:,
      call: telemetry.Submit(workflow),
      ending: telemetry.Failed(fault),
      ..,
    ) -> note(context <> "." <> workflow <> " failed:" <> fault)
    telemetry.Called(ending: telemetry.Done, ..)
    | telemetry.Called(call: telemetry.Submit(_), ..)
    | telemetry.WorkerStarted(_) -> Nil
    telemetry.Called(ending:, ..) ->
      note("unavailable:" <> string.inspect(ending))
    telemetry.PageLost(context) -> note("page lost:" <> context)
    telemetry.Quarantined(workflow:, fault:, ..) ->
      note("quarantined:" <> workflow <> ":" <> fault)
    telemetry.Unheard(event:, ..) -> note("unheard:" <> event)
    telemetry.Dropped(n) -> note("dropped:" <> int.to_string(n))
  }
}

fn ended(
  w: World,
  workflow: String,
  id: String,
  ending: telemetry.Ending,
) -> Nil {
  case ending, workflow {
    // `Refused` is inventory's answer, and the delivery is done. `Repeated` comes
    // only if the other worker had the same item at that moment.
    telemetry.Accepted, "hold_commands"
    | telemetry.Refused, "hold_commands"
    | telemetry.Repeated, "hold_commands"
    -> {
      let receipts = receipts(w, id)
      let assert Some(_) = receipts.0
      same_receipts(id, receipts)
      case count("lost:" <> id) > 0 && bump("recovered:" <> id) == 1 {
        True -> note("recovered")
        False -> Nil
      }
    }
    telemetry.Accepted, _
    | telemetry.Owed, _
    | telemetry.Refused, _
    | telemetry.Repeated, _
    -> Nil
    _, _ -> note("delayed:" <> workflow <> ":" <> string.inspect(ending))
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
    Error(error.Uncertain) if attempts < 100 -> {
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
  place_order_until(w, id, lines, now(w) + ttl)
}

fn place_order_until(
  w: World,
  id: String,
  lines: List(#(String, Int)),
  expires_at: Int,
) -> Nil {
  let assert Ok(#(_, runtime.Owed)) =
    runtime.submit(
      w.book,
      id,
      w.ord.order,
      orders.PlaceOrder(id, "customer-" <> id, lines, expires_at),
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
  let grants =
    list.map(["A", "B"], fn(sku) { at_orders(w, "o3", sku, orders.Granted) })
  let confirmations =
    list.map(["A", "B"], fn(sku) { command_done(w, Confirm(sku, "o3")) })
  list.each(list.append(grants, confirmations), stop)
  place_order(w, "o3", [#("A", 1), #("B", 1)], 60_000)
  // Inventory holds both lines, and orders has heard of neither.
  until("o3 grants lost", fn() { count("lost-acks") >= 2 }, 20_000)
  let assert Some(contract.Held) = hold_status(w, "A", "o3")
  let assert Some(contract.Held) = hold_status(w, "B", "o3")
  let assert orders.Requested = readback.line(view(w, "o3"), "A")
  let assert orders.Requested = readback.line(view(w, "o3"), "B")
  list.each(grants, go)
  // Orders is complete, and its commands are not recorded as delivered.
  until("o3 complete", status_is(w, "o3", orders.Complete), 20_000)
  until("o3 answers lost", fn() { count("lost-acks") >= 4 }, 20_000)
  list.each(confirmations, go)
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

/// o4: a hold lapses between the two confirmations, and the refused one tells
/// orders. o5: a hold request is delivered after the order's expiry. o6: a
/// grant arrives after the order already failed. All three run at once.
fn late(w: World) -> Nil {
  let t = now(w)
  let confirm_o4 = at_inventory(w, Confirm("B", "o4"))
  // The hold requests of o5 and the first one of o6 wait.
  let hold_o5 = at_inventory(w, Place("A", "o5", 1, t + 300))
  let hold_o6 = at_inventory(w, Place("B", "o6", 1, t + 60_000))
  list.each([confirm_o4, hold_o5, hold_o6], stop)
  place_order_until(w, "o4", [#("A", 1), #("B", 1)], t + 1500)
  place_order_until(w, "o5", [#("A", 1)], t + 300)
  place_order_until(w, "o6", [#("B", 1), #("C", 5)], t + 60_000)
  until("o5's expiry", fn() { now(w) >= t + 300 }, 20_000)
  go(hold_o5)
  until("o6 failed", status_is(w, "o6", orders.Failed), 20_000)
  let assert orders.Requested = readback.line(view(w, "o6"), "B")
  go(hold_o6)
  until(
    "o4's hold expired",
    fn() { hold_status(w, "B", "o4") == Some(contract.Expired) },
    20_000,
  )
  go(confirm_o4)
  until("o4 failed", status_is(w, "o4", orders.Failed), 20_000)
  until("o4 settled", settled(w, "o4"), 20_000)
  let assert orders.Released = readback.line(view(w, "o4"), "A")
  let assert orders.Lapsed = readback.line(view(w, "o4"), "B")
  let assert Some(contract.Released) = hold_status(w, "A", "o4")
  io.println(
    "postgres: a hold lapsed between confirmations; the refused confirmation failed the order and the confirmed line was released",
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

/// Three units of two. Each of the four transactions is refused once: the
/// order, inventory's refusal, its reply, and the end of the request.
fn three_of_two(w: World) -> Nil {
  set_stock(w, "T", 2)
  let expires_at = now(w) + 60_000
  let place = orders.PlaceOrder("o8", "customer-o8", [#("T", 3)], expires_at)
  let hold = Place("T", "o8", 3, expires_at)
  let ordered = Stop(w.book_pool, written(orders.order_command(), place))
  let refused = at_inventory(w, hold)
  let replied = at_orders(w, "o8", "T", orders.Rejected("oversubscribed"))
  let done = command_done(w, hold)
  list.each([ordered, refused, replied, done], stop)
  let assert Error(error.Storage("53400")) =
    runtime.submit(w.book, "o8", w.ord.order, place)
  let assert orders.View(None, []) = view(w, "o8")
  go(ordered)
  place_order_until(w, "o8", [#("T", 3)], expires_at)
  let told = fn() {
    let assert Ok(told) = runtime.settlement(w.book, "o8", w.ord.order)
    told
  }
  let retry = "inventory.hold failed:storage " <> stopped
  let waited = count(retry)
  until("the refusal stopped", fn() { count(retry) > waited }, 20_000)
  let lost = count("lost-acks")
  go(refused)
  until("the reply stopped", fn() { count("lost-acks") > lost }, 20_000)
  let assert Some(runtime.Open) = told()
  go(replied)
  until("o8 failed", status_is(w, "o8", orders.Failed), 20_000)
  let assert Some(runtime.Settled(Error(orders.Unavailable("T")))) = told()
  let recovered = count("recovered")
  go(done)
  until("o8 recovered", fn() { count("recovered") > recovered }, 20_000)
  let assert #(2, 0, 0) = within_stock(w, "T")
  let assert None = hold_status(w, "T", "o8")
  let assert Ok([]) = runtime.quarantined(w.book, 10)
  io.println(
    "postgres: three units of two were refused, with a stop at each of the four transactions; the stock was untouched and the order's caller was told once",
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
          #(id, kind(hold_outcome(w, id, Place("HOT", id, q, t + 600_000)), q))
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
    <> ", caller redeliveries "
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
        fn() { kind(hold_outcome(w, id, Place("HOT", id, q, t2 + 600_000)), q) },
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
          |> list.map(fn(_) { inventory.audit(w.stock) })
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

/// Confirmations race the deadline the runtime delivers: ten come before, and
/// twenty from 75 ms before the expiry to 20 ms after it, 5 ms apart. Each hold
/// must end with exactly one winner, and both sides must win some, or no race
/// took place. The database stamps each confirmation, so one that lands after
/// the expiry time but before the deadline is delivered is refused as lapsed
/// and the deadline then expires the hold: a loss like the one the deadline
/// wins. The answer is the SKU that they raced for.
fn race(w: World) -> String {
  let Start(name, e, ids, before) = start_line(w, 1500)
  let left = e - now(w)
  let beside =
    concurrently(
      list.index_map(list.drop(ids, 10), fn(id, i) {
        fn() {
          process.sleep(int.max(0, left - 75 + i * 5))
          confirmation(w, name, id)
        }
      }),
    )
  let confirms = list.append(before, beside)
  until(
    "race settled",
    fn() {
      let assert Some(race) = sku(w, name)
      list.all(dict.values(race.holds), fn(h) { h.status != contract.Held })
    },
    20_000,
  )
  let #(won, lost) =
    list.fold(confirms, #(0, 0), fn(acc, pair) {
      let #(id, outcome) = pair
      case outcome, hold_status(w, name, id) {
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
  let assert #(100, confirmed, 0) = within_stock(w, name)
  let assert True = confirmed == won
  let assert True = won > 0 && lost > 0 as "only one side of the race won"
  io.println(
    "postgres: "
    <> int.to_string(list.length(ids))
    <> " confirmations raced the delivered expiry deadline -> "
    <> int.to_string(won)
    <> " confirmed, "
    <> int.to_string(lost)
    <> " expired, exactly one winner per hold",
  )
  name
}

type Confirmed =
  #(String, runtime.Outcome(contract.HoldAnswer, contract.HoldRefusal))

/// Thirty holds with one expiry, ten of them confirmed.
type Start {
  Start(sku: String, expiry: Int, ids: List(String), confirmed: List(Confirmed))
}

fn confirmation(w: World, name: String, id: String) -> Confirmed {
  #(id, hold_outcome(w, "rc-" <> name <> id, Confirm(name, id)))
}

/// A hold's expiry is fixed when it is placed, before it is known how long a
/// busy machine takes to place thirty. If less than 100 ms are left for the
/// race then, start again with twice the time.
fn start_line(w: World, lead: Int) -> Start {
  let name = "RACE" <> int.to_string(lead)
  set_stock(w, name, 100)
  let e = now(w) + lead
  let ids =
    int.range(from: 0, to: 30, with: [], run: fn(acc, i) {
      ["r" <> int.to_string(i), ..acc]
    })
  let placed =
    concurrently(
      list.map(ids, fn(id) {
        fn() { hold_outcome(w, "rp-" <> name <> id, Place(name, id, 1, e)) }
      }),
    )
  let confirmed =
    concurrently(
      list.map(list.take(ids, 10), fn(id) { fn() { confirmation(w, name, id) } }),
    )
  case e - now(w) >= 100 {
    True -> {
      let assert True =
        list.all(placed, fn(o) {
          case o {
            runtime.Accepted(_) -> True
            _ -> False
          }
        })
      Start(name, e, ids, confirmed)
    }
    False -> {
      let assert True = lead < 48_000
        as "thirty holds and ten confirmations took longer than 48 s"
      start_line(w, lead * 2)
    }
  }
}

/// Fresh definitions open the same schemas; every fact is read back.
fn durable(before: World, raced: String) -> Nil {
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
    #("o8", orders.Failed, [#("T", orders.Refused, None)]),
  ]
  list.each(expect, fn(order) {
    let #(id, status, lines) = order
    let assert True = readback.order(view(w, id)).status == status as id
    let assert Ok(Some(runtime.Settled(told))) =
      runtime.settlement(w.book, id, w.ord.order)
    let assert True = result.is_ok(told) == { status == orders.Complete } as id
    list.each(lines, fn(l) {
      let assert True = readback.line(view(w, id), l.0) == l.1 as { id <> l.0 }
      let assert True = hold_status(w, l.0, id) == l.2 as { id <> l.0 }
    })
  })
  let assert #(10, 4, 0) = within_stock(w, "A")
  let assert #(5, 3, 0) = within_stock(w, "B")
  let assert #(1, 0, 0) = within_stock(w, "C")
  let _ = within_stock(w, "HOT")
  let _ = within_stock(w, raced)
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

/// Each context's commands on its memory store and on this one.
fn agreed(w: World) -> Nil {
  let assert Ok(inv) = inventory.new(inventory.memory())
  let due = now(w) + 600_000
  let shelf = fn(store) {
    dict.get(runtime.data(store), "S") |> option.from_result
  }
  let #(steps, outcomes) = list.unzip(scenario.holds(w.inv, due))
  let #(same, _) = list.unzip(scenario.holds(inv, due))
  conformance.run(
    postgres: conformance.side(w.stock, fn(_) { sku(w, "S") }, steps),
    memory: conformance.side(modelled(inv.definition), shelf, same),
  )
  |> came_to(outcomes)
  let assert True = sku(w, "S") == scenario.held(due)

  let assert Ok(ord) = orders.new(orders.memory())
  let both = fn(read) { #(read("s"), read("u")) }
  let order = fn(store) {
    use id <- both
    dict.get(runtime.data(store), id) |> result.unwrap(View(None, []))
  }
  let #(steps, outcomes) = list.unzip(scenario.placing(w.ord))
  let #(same, _) = list.unzip(scenario.placing(ord))
  conformance.run(
    postgres: conformance.side(w.book, fn(_) { both(view(w, _)) }, steps),
    memory: conformance.side(modelled(ord.definition), order, same),
  )
  |> came_to(outcomes)
  let assert True = both(view(w, _)) == #(scenario.placed(), scenario.vast())
  Nil
}

fn modelled(
  definition: context.Definition(port.Memory(Dict(String, a))),
) -> Store(port.Memory(Dict(String, a))) {
  runtime.memory(definition, dict.new()) |> runtime.checked
}

fn came_to(told: Result(List(String), String), outcomes: List(String)) -> Nil {
  case told {
    Error(difference) -> panic as difference
    Ok(told) -> {
      let assert True = told == outcomes as string.inspect(told)
      Nil
    }
  }
}

pub fn main() -> Nil {
  counters()
  let w =
    open(pool("inventory_pool", "inventory"), pool("orders_pool", "orders"))
  // Before the workers start: they would answer the order's messages.
  agreed(w)
  io.println(
    "postgres: memory and PostgreSQL agreed after each stock, hold and order command, in receipts, tables and queued work, and refused the same numbers and sums past their column",
  )
  let observer = process.new_name("observer")
  let stock_rt = runtime.observed(w.stock, by: observer)
  let book = runtime.observed(w.book, by: observer)
  let assert Ok(book_rt) =
    runtime.link(book, bridge.commands(w.ord, w.inv), to: stock_rt)
  stoppable(w.stock_pool, "inventory")
  stoppable(w.book_pool, "orders")
  let assert Ok(_) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(telemetry.observer(observer, observe(w, _)))
    |> supervisor.add(runtime.supervised(stock_rt, duration.milliseconds(10)))
    |> supervisor.add(runtime.supervised(stock_rt, duration.milliseconds(10)))
    |> supervisor.add(runtime.supervised(book_rt, duration.milliseconds(10)))
    |> supervisor.add(runtime.supervised(book_rt, duration.milliseconds(10)))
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
  three_of_two(w)
  let assert 0 = count("mismatch")
  let assert 5 = count("lost-acks")
  let waited = count("inventory.hold failed:storage " <> stopped)
  let assert True = waited > 0
  io.println(
    "postgres: "
    <> int.to_string(count("lost-acks"))
    <> " lost acknowledgements, all redelivered with the recorded outcome; "
    <> int.to_string(waited)
    <> " deliveries deferred while a receiver was not ready",
  )
  unstoppable(w.stock_pool, "inventory")
  unstoppable(w.book_pool, "orders")
  hot(w)
  let raced = race(w)
  durable(w, raced)
}
