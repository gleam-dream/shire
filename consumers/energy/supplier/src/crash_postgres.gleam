//// Workers and whole programs that are killed: `gleam run -m crash_postgres`.
//// Households have their months recorded, corrected, doubted, billed and paid,
//// and switch to another tariff; every second one withdraws while the grid
//// operator has the order. First nothing fails. Then the workers are killed again
//// and again, and then the program, as another process of the operating system.
//// Whoever was killed starts again, and sends everything again under the same
//// IDs. All must come to the same end, with the same number of turns, the same
//// letters, and each order carried out once by the grid operator.

import billing/account.{TariffStarted}
import billing/bill.{
  type Bill, Bill, Billed, Correction, CreditNote, Dispute, Disputed, Pay,
}
import billing/postgres as bills
import billing/price.{Tariff}
import contracts.{SwitchOver, Undo}
import contracts/ids.{Household, OfferId, TariffId}
import contracts/month.{Month}
import contracts/offer.{Accept, Save, Terms, Used}
import contracts/postgres as sales
import contracts/switch.{
  type Stage, Active, GridAccepted, GridAnswered, GridUndone, Withdraw,
  Withdrawn,
}
import contracts/tariff.{Open, Prices}
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/process.{type Name, type Pid}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, Some}
import gleam/pair
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import metering/meter.{type Meter, Basic, Exchanged}
import metering/postgres as meters
import metering/reading.{Confirm, Correct, Known, Record}
import pog
import shire/error.{type Declined, Rejected, RetryLater}
import shire/port.{type Postgres}
import shire/runtime.{type Store}
import supplier.{type Supplier}
import supplier/grid.{Later, Now}
import trial.{accepted, eventually, feb, jan}

pub fn main() -> Nil {
  let pool = trial.pool()
  let app = open(pool)
  list.each(["letters", "orders"], fn(table) {
    trial.execute(pool, "CREATE TABLE public." <> table <> " (
      id text PRIMARY KEY, household text NOT NULL, says text NOT NULL,
      came integer NOT NULL DEFAULT 1)")
  })

  let calm = names("calm", from: 0, count: 2)
  trial.working(trial.stores(app), fn() { live(pool, app, calm) })
  trial.settle(app)
  let once = receipts(pool)

  let #(lived, kills) = with_killed_workers(pool, app, 0, 0)
  trial.settle(app)
  list.each(names("worker", from: 0, count: lived), same_end(pool, app, _))
  let pairs = lived / 2
  assert receipts(pool) == times(once, 1 + pairs)
  io.println(
    "crash: "
    <> int.to_string(lived)
    <> " households came to the same end, with the same turns, while the workers were killed "
    <> int.to_string(kills)
    <> " times",
  )

  let #(kills, midway) = with_killed_programs(pool)
  trial.settle(app)
  list.each(programs(), same_end(pool, app, _))
  assert receipts(pool) == times(once, 1 + pairs + 6)
  assert kills >= 10 && midway * 2 >= kills
  io.println(
    "crash: 12 households came to the same end, with the same turns, while the program was killed "
    <> int.to_string(kills)
    <> " times, "
    <> int.to_string(midway)
    <> " of them with work under way",
  )
  io.println(
    "crash: the grid operator carried out each order once, and has switched those that we have switched. "
    <> int.to_string(again(pool))
    <> " letters and orders came again and were kept once",
  )
}

/// `calm 0`, `calm 1` and so on.
fn names(of: String, from from: Int, count count: Int) -> List(String) {
  list.repeat(of, count)
  |> list.index_map(fn(name, n) { name <> " " <> int.to_string(from + n) })
}

fn programs() -> List(String) {
  names("program", from: 0, count: 12)
}

/// Every second one.
fn withdraws(household: String) -> Bool {
  let assert Ok(#(_, number)) = string.split_once(household, " ")
  let assert Ok(number) = int.parse(number)
  number % 2 == 1
}

// --- the world outside ---------------------------------------------------------

/// The post and the grid operator each have a table, so what they were given
/// outlives our program. The first of the month has always come.
fn open(pool: Name(pog.Message)) -> Supplier {
  let waits = supplier.waits()
  let contracts =
    contracts.Waits(..waits.contracts, first_day: fn(_) { timestamp.unix_epoch })
  let assert Ok(app) =
    supplier.open(
      pool,
      supplier.Waits(..waits, contracts:),
      post: fn(id, letter) {
        let #(household, says) = case letter {
          Bill(household, month, cents) -> #(household, #("bill", month, cents))
          Correction(household, month, cents) -> #(
            household,
            #("correction", month, cents),
          )
          CreditNote(household, month, cents) -> #(
            household,
            #("credit note", month, cents),
          )
        }
        keep(pool, "letters", id, household, string.inspect(says))
      },
      order: fn(id, order) {
        let Household(household) = order.household
        case order {
          SwitchOver(switch:, ..) -> {
            use Nil <- result.map(keep(
              pool,
              "orders",
              id,
              household,
              over(switch),
            ))
            case withdraws(household) {
              True -> Later
              False -> Now(GridAccepted)
            }
          }
          Undo(switch:, ..) -> {
            use Nil <- result.map(keep(
              pool,
              "orders",
              id,
              household,
              undo(switch),
            ))
            Now(GridUndone)
          }
        }
      },
    )
  app
}

fn over(switch: Int) -> String {
  "switch " <> int.to_string(switch)
}

fn undo(switch: Int) -> String {
  "undo " <> int.to_string(switch)
}

/// `Ok` once it is in the table. The same ID must say the same again.
fn keep(
  pool: Name(pog.Message),
  table: String,
  id: String,
  household: String,
  says: String,
) -> Result(Nil, Declined) {
  let kept =
    pog.query("INSERT INTO public." <> table <> " AS kept (id, household, says)
      VALUES ($1, $2, $3) ON CONFLICT (id) DO UPDATE SET came = kept.came + 1
      WHERE (kept.household, kept.says) = (excluded.household, excluded.says)")
    |> pog.parameter(pog.text(id))
    |> pog.parameter(pog.text(household))
    |> pog.parameter(pog.text(says))
    |> pog.execute(pog.named_connection(pool))
  case kept {
    Ok(pog.Returned(count: 1, ..)) -> Ok(Nil)
    Ok(_) -> Error(Rejected("this ID was given for something else"))
    Error(problem) -> Error(RetryLater(string.inspect(problem)))
  }
}

/// What was kept for a household, with the IDs.
fn given(
  pool: Name(pog.Message),
  table: String,
  household: String,
) -> List(#(String, String)) {
  let row = {
    use says <- decode.field(0, decode.string)
    use id <- decode.field(1, decode.string)
    decode.success(#(says, id))
  }
  let assert Ok(found) =
    pog.query(
      "SELECT says, id FROM public."
      <> table
      <> " WHERE household = $1 ORDER BY says",
    )
    |> pog.parameter(pog.text(household))
    |> pog.returning(row)
    |> pog.execute(pog.named_connection(pool))
  found.rows
}

fn again(pool: Name(pog.Message)) -> Int {
  count(
    pool,
    "SELECT ((SELECT sum(came - 1) FROM public.letters)
      + (SELECT sum(came - 1) FROM public.orders))::integer",
  )
}

// --- what happens to a household ---------------------------------------------

/// Side by side, until all have come to the end.
fn live(
  pool: Name(pog.Message),
  app: Supplier,
  households: List(String),
) -> Nil {
  let done = process.new_subject()
  list.each(households, fn(household) {
    process.spawn(fn() {
      story(app, household)
      switches(pool, app, household)
      process.send(done, Nil)
    })
  })
  use _ <- list.each(households)
  let assert Ok(Nil) = process.receive(done, 60_000)
  Nil
}

/// It can begin again at any point: each ID then gives the first outcome, and
/// what it waits for has happened or still will.
fn story(app: Supplier, household: String) -> Nil {
  let id = fn(what) { household <> "/" <> what }
  let read = fn(what, command) {
    accepted(app.stores.metering, id(what), app.metering.reading, command)
  }
  let to_bill = fn(what, command) {
    accepted(app.stores.billing, id(what), app.billing.bill, command)
  }
  let billed = fn(month, holds: fn(Bill) -> Bool) {
    use <- eventually(household <> " is billed")
    option.map(trial.bill(app, household, month), holds) == Some(True)
  }
  let has = fn(version) { fn(bill: Bill) { bill.used.version >= version } }

  trial.moves_in(app, household)
  read("jan", Record(household, jan, 200, 100))
  read("feb", Record(household, feb, 100, 200))
  billed(jan, has(1))
  billed(feb, has(1))
  read("jan 2", Correct(household, jan, 190, 100))
  billed(jan, has(2))

  to_bill("dispute", Dispute(household, jan))
  eventually(household <> " is asked", fn() {
    let assert Some(Known(_, verifying)) = trial.month(app, household, jan)
    let answered =
      option.map(trial.bill(app, household, jan), is_disputed) == Some(False)
    verifying || answered
  })
  let last = last_version(household)
  let looked = case last {
    3 -> Correct(household, jan, 180, 100)
    _ -> Confirm(household, jan)
  }
  read("looked", looked)
  billed(jan, fn(bill) { has(last)(bill) && !is_disputed(bill) })

  // The tariff of February comes late.
  let night = Tariff("night", 34_000, 20_000, 1200)
  accepted(
    app.stores.billing,
    id("night"),
    app.billing.account,
    TariffStarted(household, feb, night),
  )
  billed(feb, fn(bill) { list.length(bill.lines(bill)) == 2 })
  list.each([jan, feb], fn(month) {
    let assert Some(bill) = trial.bill(app, household, month)
    let paid = "paid " <> int.to_string(month)
    to_bill(paid, Pay(household, month, id(paid), bill.total(bill)))
  })
}

/// The doubt about January ends with a correction, or not for one that withdraws.
fn last_version(household: String) -> Int {
  case withdraws(household) {
    True -> 2
    False -> 3
  }
}

/// It accepts an offer, and its meter is exchanged. One that withdraws does so
/// before the grid operator answers, which then has to undo it.
fn switches(pool: Name(pog.Message), app: Supplier, name: String) -> Nil {
  let store = app.stores.contracts
  let #(household, night) = #(Household(name), TariffId("night"))
  let id = fn(what) { name <> "/" <> what }
  let to_offer = fn(what, command) {
    accepted(store, id(what), app.contracts.offer, command)
  }
  let to_switch = fn(id, command) {
    accepted(store, id, app.contracts.switch, command)
  }
  let prices = Prices(day: 34_000, night: 20_000, monthly_fee: 1200)
  accepted(store, "night", app.contracts.tariff, Open(night, prices))
  let versions = [#(Month(jan), last_version(name)), #(Month(feb), 1)]
  eventually("contracts knows the last versions", fn() {
    sales.versions(store, household) == Ok(versions)
  })
  let months = list.map(versions, fn(known) { Used(known.0, known.1) })
  let offer = OfferId("night")
  let terms = Terms(night, present: 1, offered: 1, months:)
  to_offer("save", Save(household, offer, terms))
  to_offer("accept", Accept(household, offer))
  eventually("a visit is booked", fn() { meter(app, name) != Some(Basic) })
  let exchanged = Exchanged(name)
  accepted(app.stores.metering, id("new"), app.metering.meter, exchanged)
  let comes_to = fn(holds: fn(Stage) -> Bool) {
    use <- eventually("the switch of " <> name <> " ends")
    let assert Ok(switch) = sales.stored_switch(store, household)
    option.map(switch, fn(switch) { holds(switch.stage) }) == Some(True)
  }
  case withdraws(name) {
    False -> comes_to(is_active)
    True -> {
      let order = fn() { list.key_find(given(pool, "orders", name), over(1)) }
      eventually("the grid operator has the order", fn() {
        order() != Error(Nil)
      })
      let assert Ok(order) = order()
      to_switch(id("withdraw"), Withdraw(household, 1))
      to_switch("grid:" <> order, GridAnswered(household, 1, GridAccepted))
      comes_to(fn(stage) { stage == Withdrawn })
    }
  }
}

fn is_active(stage: Stage) -> Bool {
  case stage {
    Active(_) -> True
    _ -> False
  }
}

fn meter(app: Supplier, household: String) -> Option(Meter) {
  let assert Ok(meter) =
    runtime.read(app.stores.metering, meters.meter(_, household))
  meter
}

fn is_disputed(bill: Bill) -> Bool {
  case bill {
    Billed(stage: Disputed, ..) -> True
    _ -> False
  }
}

// --- the end --------------------------------------------------------------------

/// As the calm household with the same story, in every context and outside.
fn same_end(pool: Name(pog.Message), app: Supplier, household: String) -> Nil {
  let calm = case withdraws(household) {
    True -> "calm 1"
    False -> "calm 0"
  }
  let of = fn(name) {
    let store = app.stores.contracts
    let assert Ok([_, _] as all) = bills.bills(app.stores.billing, name)
    let assert Ok(periods) = sales.periods(store, Household(name))
    let assert Ok(Some(switch)) = sales.stored_switch(store, Household(name))
    let says = fn(table) { list.map(given(pool, table, name), pair.first) }
    let months = list.map([jan, feb], trial.month(app, name, _))
    let orders = says("orders")
    // Each order once, and what was not undone there is active here.
    assert orders
      == case is_active(switch.stage) {
        True -> [over(1)]
        False -> [over(1), undo(1)]
      }
    let outside = #(says("letters"), orders)
    #(all, months, meter(app, name), periods, switch, outside)
  }
  assert #(household, of(household)) == #(household, of(calm))
}

/// How many turns each workflow, and how many deliveries each outlet, event and
/// listener has recorded. The two tariffs are opened once for all.
fn receipts(pool: Name(pog.Message)) -> List(#(String, Int)) {
  let row = {
    use name <- decode.field(0, decode.string)
    use count <- decode.field(1, decode.int)
    decode.success(#(name, count))
  }
  let assert Ok(found) =
    ["metering", "contracts", "billing"]
    |> list.map(fn(context) {
      "SELECT '"
      <> context
      <> " ' || machine, count(*) FROM "
      <> context
      <> ".shire_journal WHERE machine <> 'tariff' GROUP BY machine"
    })
    |> string.join(" UNION ALL ")
    |> string.append(" ORDER BY 1")
    |> pog.query
    |> pog.returning(row)
    |> pog.execute(pog.named_connection(pool))
  found.rows
}

fn times(receipts: List(#(String, Int)), n: Int) -> List(#(String, Int)) {
  list.map(receipts, fn(one) { #(one.0, one.1 * n) })
}

// --- workers ---------------------------------------------------------------------

@external(erlang, "trial_ffi", "kill_worker")
fn kill_worker(supervisor: Pid) -> Nil

/// Eight households at a time, until ten workers were killed. Gives how many
/// households there were, and how many kills.
fn with_killed_workers(
  pool: Name(pog.Message),
  app: Supplier,
  lived: Int,
  kills: Int,
) -> #(Int, Int) {
  use <- bool.guard(kills >= 10, #(lived, kills))
  let households = names("worker", from: lived, count: 8)
  let done = process.new_subject()
  process.spawn(fn() {
    live(pool, app, households)
    process.send(done, Nil)
  })
  let start = fn(store: Store(Postgres)) {
    let assert Ok(worker) = runtime.start(store, poll: duration.milliseconds(5))
    #(store, worker.pid)
  }
  let workers = list.map(trial.stores(app), start)
  let kills = kill_in_turn(done, start, workers, kills)
  with_killed_workers(pool, app, lived + 8, kills)
}

fn kill_in_turn(
  done: process.Subject(Nil),
  start: fn(Store(Postgres)) -> #(Store(Postgres), Pid),
  workers: List(#(Store(Postgres), Pid)),
  kills: Int,
) -> Int {
  let assert [#(store, worker), ..others] = workers
  case process.receive(done, int.random(12)) {
    Ok(Nil) -> {
      list.each(workers, fn(one) { kill_worker(one.1) })
      kills
    }
    Error(Nil) -> {
      kill_worker(worker)
      kill_in_turn(done, start, list.append(others, [start(store)]), kills + 1)
    }
  }
}

// --- programs -----------------------------------------------------------------------

type Child

@external(erlang, "trial_ffi", "child")
fn begin(module: String) -> Child

@external(erlang, "trial_ffi", "running")
fn running(child: Child) -> Bool

@external(erlang, "trial_ffi", "kill")
fn kill(child: Child) -> #(Int, String)

@external(erlang, "trial_ffi", "end_child")
fn end_child(child: Child) -> #(Int, String)

/// The program that is killed.
pub fn child() -> Nil {
  let pool = trial.pool()
  let app = open(pool)
  trial.working(trial.stores(app), fn() { live(pool, app, programs()) })
}

/// Each program is killed when it has recorded some receipts, the first after one
/// and each later one after some more, until one comes to the end. Gives how many
/// were killed, and how many of them while something was due.
fn with_killed_programs(pool: Name(pog.Message)) -> #(Int, Int) {
  kill_programs(pool, 0, 0)
}

fn kill_programs(
  pool: Name(pog.Message),
  kills: Int,
  midway: Int,
) -> #(Int, Int) {
  let child = begin("crash_postgres")
  let until = recorded(pool) + 1 + { kills * 7 } % 40
  case reached(pool, until, child) {
    True -> {
      kill(child)
      let midway = midway + int.min(1, due(pool))
      kill_programs(pool, kills + 1, midway)
    }
    // The rest was less than that.
    False -> {
      let assert #(0, _) = end_child(child)
      #(kills, midway)
    }
  }
}

/// Whether so much was recorded before the program came to its end.
fn reached(pool: Name(pog.Message), until: Int, child: Child) -> Bool {
  use <- bool.guard(recorded(pool) >= until, True)
  use <- bool.guard(!running(child), False)
  process.sleep(1)
  reached(pool, until, child)
}

fn recorded(pool: Name(pog.Message)) -> Int {
  int.sum(list.map(receipts(pool), fn(one) { one.1 }))
}

/// What could be delivered now. A deadline of some days is none of it.
fn due(pool: Name(pog.Message)) -> Int {
  count(
    pool,
    "SELECT count(*) FROM (SELECT due FROM metering.shire_pending
      UNION ALL SELECT due FROM contracts.shire_pending
      UNION ALL SELECT due FROM billing.shire_pending) AS waiting
      WHERE due <= extract(epoch FROM clock_timestamp()) * 1000",
  )
}

fn count(pool: Name(pog.Message), query: String) -> Int {
  let assert Ok(found) =
    pog.query(query)
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(pog.named_connection(pool))
  result.unwrap(list.first(found.rows), 0)
}
