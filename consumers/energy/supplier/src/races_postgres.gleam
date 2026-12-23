//// Two that come at the same moment: `gleam run -m races_postgres`. Each race
//// is first run in both orders, one after the other, which must come to the two
//// ends that `main` names. Then new households run it at once, until each of the
//// two was seen while the calls overlapped, and never see a third.

import billing/bill
import billing/postgres as bills
import contracts.{SwitchOver, Undo}
import contracts/contract.{Begin}
import contracts/ids.{type Household, Household, OfferId, TariffId}
import contracts/month.{type Month, Month}
import contracts/offer.{Accept, Save, Terms, Used}
import contracts/postgres as sales
import contracts/switch.{
  type Stage, Active, AskingGrid, GridAccepted, GridUndone, Outdated, Scheduled,
  Undoing, Withdraw, Withdrawn,
}
import contracts/tariff.{Open, Prices}
import contracts/usage.{Heard}
import gleam/erlang/process.{type Name}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import metering/meter.{Install}
import metering/reading.{Correct, Record}
import pog
import shire/error.{Obsolete}
import shire/port.{type Postgres}
import shire/runtime.{type Store, type Ticket, Accepted}
import shire/workflow.{type Address}
import supplier.{type Supplier}
import supplier/grid.{type Grid, AtOnce, Silent}
import trial.{accepted}

const flat = TariffId("flat")

const night = TariffId("night")

type Race {
  Race(
    name: String,
    waits: supplier.Waits,
    manner: fn(contracts.GridOrder) -> grid.Manner,
    /// Brings the household to the point where both may come. Each says what it
    /// was told.
    begin: fn(Place, Household) -> #(fn() -> String, fn() -> String),
    /// What comes of it if the first wins, and if the second does.
    ends: #(End, End),
  )
}

type End {
  End(told: #(String, String), switch: Option(Stage))
}

type Place {
  Place(app: Supplier, grid: Grid)
}

pub fn main() -> Nil {
  let pool = trial.pool()
  let app = trial.open(pool)
  let sell = fn(tariff, prices) {
    accepted(
      app.stores.contracts,
      tariff,
      app.contracts.tariff,
      Open(TariffId(tariff), prices),
    )
  }
  sell("flat", Prices(30_000, 30_000, 1000))
  sell("night", Prices(30_000, 18_000, 1000))

  let next = month.after(timestamp.system_time())
  let corrected = string.inspect(offer.MonthsCorrected([last_month()]))
  let waits = supplier.waits()
  let at_once = duration.seconds(0)
  let contracts = waits.contracts
  let agrees = fn(order) {
    case order {
      SwitchOver(..) -> AtOnce(GridAccepted)
      Undo(..) -> AtOnce(GridUndone)
    }
  }
  list.each(
    [
      Race("an acceptance and a correction", waits, agrees, accept_correct, #(
        End(#("Accepted(Accepted(1))", "Accepted(Nil)"), Some(Outdated)),
        End(#("Refused(" <> corrected <> ")", "Accepted(Nil)"), None),
      )),
      Race("two acceptances of two offers", waits, agrees, accept_twice, #(
        End(
          #("Accepted(Accepted(1))", "Refused(SwitchOpen)"),
          Some(Scheduled(next)),
        ),
        End(
          #("Refused(SwitchOpen)", "Accepted(Accepted(1))"),
          Some(Scheduled(next)),
        ),
      )),
      Race(
        "a withdrawal and the first of the month",
        supplier.Waits(
          ..waits,
          contracts: contracts.Waits(..contracts, first_day: has_come),
        ),
        agrees,
        withdraw_begin,
        #(
          End(
            #(
              "Accepted(" <> string.inspect(AskingGrid(Undoing(next))) <> ")",
              "obsolete",
            ),
            Some(Withdrawn),
          ),
          End(#("Refused(NotNow)", "accepted"), Some(Active(next))),
        ),
      ),
      Race(
        "a payment and its last day",
        supplier.Waits(..waits, to_pay: at_once),
        agrees,
        pay_fall_due,
        #(
          End(#("Accepted(Nil)", "obsolete"), None),
          End(#("Accepted(Nil)", "accepted"), None),
        ),
      ),
      Race(
        "the grid operator's answer and the end of its ten days",
        supplier.Waits(
          ..waits,
          contracts: contracts.Waits(..contracts, grid: at_once),
        ),
        fn(_) { Silent },
        answer_time_up,
        #(
          End(#("200", "obsolete"), Some(Scheduled(next))),
          End(#("200", "accepted"), Some(Scheduled(next))),
        ),
      ),
    ],
    run(pool, _),
  )
}

fn has_come(_: Month) -> Timestamp {
  timestamp.unix_epoch
}

fn run(pool: Name(pog.Message), race: Race) -> Nil {
  let grid = grid.start(race.manner)
  let assert Ok(app) =
    supplier.open(
      pool,
      race.waits,
      post: fn(_, _) { Ok(Nil) },
      order: fn(id, order) { grid.ask(grid, id, order) },
    )
  let place = Place(app, grid)
  let round = fn(number, both) {
    let household = Household(race.name <> " " <> int.to_string(number))
    let #(one, other) = race.begin(place, household)
    let #(said, overlapped) = both(one, other)
    settle(app)
    let #(switch, others) = stands(place, household)
    #(#(End(said, switch), others), overlapped)
  }
  let #(first, _) =
    round(1, fn(one, other) {
      let said = one()
      #(#(said, other()), False)
    })
  let #(second, _) =
    round(2, fn(one, other) {
      let said = other()
      #(#(one(), said), False)
    })
  assert #(first.0, second.0) == race.ends
  let #(firsts, seconds) = repeat(round, first, second, 3, 0, #(0, 0))
  io.println(
    "races: "
    <> race.name
    <> ": while they overlapped the first won "
    <> int.to_string(firsts)
    <> " times and the second "
    <> int.to_string(seconds)
    <> ", and nothing else came of it",
  )
}

/// Until each was seen at least three times. `lead` is how many milliseconds the
/// first starts before the second. It moves until the one that has won less
/// often wins, and further back if the calls no longer overlap.
fn repeat(
  round,
  first: end,
  second: end,
  number: Int,
  lead: Int,
  seen: #(Int, Int),
) {
  let #(end, overlapped) =
    round(number, fn(one, other) { at_once(one, other, lead:) })
  let more = case seen.0 <= seen.1 {
    True -> 1
    False -> -1
  }
  let #(winner, seen) = case end == first, end == second, overlapped {
    True, _, True -> #(1, #(seen.0 + 1, seen.1))
    _, True, True -> #(-1, #(seen.0, seen.1 + 1))
    True, _, False -> #(1, seen)
    _, True, False -> #(-1, seen)
    False, False, _ -> panic as { "a third end: " <> string.inspect(end) }
  }
  let lead = case winner == more, overlapped {
    False, _ -> lead + more
    True, False -> lead - more
    True, True -> lead
  }
  case int.min(seen.0, seen.1) >= 3 {
    True -> seen
    False if number > 200 ->
      panic as { "only one order was seen: " <> string.inspect(seen) }
    False -> repeat(round, first, second, number + 1, lead, seen)
  }
}

/// Gives what they were told, and whether their calls overlapped.
fn at_once(
  one: fn() -> String,
  other: fn() -> String,
  lead lead: Int,
) -> #(#(String, String), Bool) {
  let start = fn(what: fn() -> String, late) {
    let done = process.new_subject()
    process.spawn(fn() {
      process.sleep(int.max(late, 0))
      let from = timestamp.system_time()
      let said = what()
      process.send(done, #(said, from, timestamp.system_time()))
    })
    done
  }
  let #(one, other) = #(start(one, -lead), start(other, lead))
  let assert Ok(#(said, from, until)) = process.receive(one, 15_000)
  let assert Ok(#(other_said, other_from, other_until)) =
    process.receive(other, 15_000)
  let overlapped =
    timestamp.compare(from, other_until) == order.Lt
    && timestamp.compare(other_from, until) == order.Lt
  #(#(said, other_said), overlapped)
}

// --- the races --------------------------------------------------------------

fn accept_correct(place: Place, household: Household) {
  offered(place, household)
  let app = place.app
  let #(id, month) = #(household.id, last_month())
  accepted(
    app.stores.metering,
    id <> "/fixed",
    app.metering.reading,
    Correct(id, month.count, 190, 100),
  )
  // As the link submits it, which delivers it once more afterwards.
  let heard = Heard(household, month, 2)
  #(
    accept(app, household, "1"),
    submit(app.stores.contracts, id <> "/heard", app.contracts.use_known, heard),
  )
}

fn accept_twice(place: Place, household: Household) {
  offered(place, household)
  #(accept(place.app, household, "1"), accept(place.app, household, "2"))
}

fn withdraw_begin(place: Place, household: Household) {
  offered(place, household)
  let _ = accept(place.app, household, "1")()
  deliver_until(place.app, household, fn(stage) {
    case stage {
      Scheduled(_) -> True
      _ -> False
    }
  })
  let store = place.app.stores.contracts
  let time_up = due(store, "switch")
  #(
    submit(
      store,
      household.id <> "/withdraw",
      place.app.contracts.switch,
      Withdraw(household, 1),
    ),
    fn() { deliver(store, time_up) },
  )
}

fn pay_fall_due(place: Place, household: Household) {
  let app = place.app
  moves_in(app, household)
  let store = app.stores.billing
  deliver_all_but(app, "bill")
  let fall_due = due(store, "bill")
  let pay = bill.Pay(household.id, last_month().count, household.id, 10_000)
  #(submit(store, household.id <> "/pay", app.billing.bill, pay), fn() {
    deliver(store, fall_due)
  })
}

fn answer_time_up(place: Place, household: Household) {
  let app = place.app
  offered(place, household)
  let _ = accept(app, household, "1")()
  deliver_until(app, household, fn(stage) {
    case stage {
      AskingGrid(_) -> True
      _ -> False
    }
  })
  let store = app.stores.contracts
  let time_up = due(store, "switch")
  take(store, "grid")
  let notices = process.new_subject()
  grid.call_back(place.grid, fn(notice) {
    process.send(notices, notice)
    200
  })
  let assert Ok(Nil) =
    grid.decide(place.grid, SwitchOver(household, 1), GridAccepted)
  let assert Ok(notice) = process.receive(notices, 3000)
  let webhook = grid.webhook(store, app.contracts)
  #(fn() { int.to_string(webhook(notice)) }, fn() { deliver(store, time_up) })
}

// --- what they are made of --------------------------------------------------

fn last_month() -> Month {
  Month(month.after(timestamp.system_time()).count - 2)
}

/// It has a meter that counts the night, the flat tariff, and one month.
fn moves_in(app: Supplier, household: Household) -> Nil {
  let id = household.id
  let store = app.stores.metering
  accepted(store, id <> "/meter", app.metering.meter, Install(id, True))
  accepted(
    app.stores.contracts,
    id <> "/begin",
    app.contracts.contract,
    Begin(household, flat, last_month()),
  )
  accepted(
    store,
    id <> "/read",
    app.metering.reading,
    Record(id, last_month().count, 200, 100),
  )
}

/// It has saved two offers for the night tariff as well.
fn offered(place: Place, household: Household) -> Nil {
  let app = place.app
  moves_in(app, household)
  settle(app)
  let terms = Terms(night, 10_000, 8800, [Used(last_month(), 1)])
  use offer <- list.each(["1", "2"])
  accepted(
    app.stores.contracts,
    household.id <> "/save " <> offer,
    app.contracts.offer,
    Save(household, OfferId(offer), terms),
  )
}

fn accept(
  app: Supplier,
  household: Household,
  offer: String,
) -> fn() -> String {
  submit(
    app.stores.contracts,
    household.id <> "/accept " <> offer,
    app.contracts.offer,
    Accept(household, OfferId(offer)),
  )
}

fn submit(
  store: Store(Postgres),
  id: String,
  address: Address(c, a, r),
  command: c,
) -> fn() -> String {
  fn() {
    let assert Ok(#(_, outcome)) = runtime.submit(store, id, address, command)
    string.inspect(outcome)
  }
}

/// The one item that is due for a workflow, an outlet or a listener.
fn due(store: Store(Postgres), for: String) -> Ticket {
  let assert Ok(ready) = runtime.ready(store, 100)
  let assert [ticket] =
    list.filter(ready, fn(ticket) { runtime.workflow(ticket) == for })
    as for
  ticket
}

fn take(store: Store(Postgres), for: String) -> String {
  deliver(store, due(store, for))
}

/// Whoever came first may have made it obsolete.
fn deliver(store: Store(Postgres), ticket: Ticket) -> String {
  case runtime.deliver(store, ticket) {
    Ok(#(_, runtime.Recorded(outcome: Accepted(_), ..))) -> "accepted"
    Ok(#(_, recorded)) -> string.inspect(recorded.outcome)
    Error(Obsolete) -> "obsolete"
    Error(fault) -> panic as string.inspect(fault)
  }
}

/// Deliver by hand until nothing is due.
fn settle(app: Supplier) -> Nil {
  deliver_all_but(app, "")
}

fn deliver_all_but(app: Supplier, held: String) -> Nil {
  let delivered = {
    use store <- list.map([
      app.stores.contracts,
      app.stores.metering,
      app.stores.billing,
    ])
    let assert Ok(ready) = runtime.ready(store, 100)
    let ready =
      list.filter(ready, fn(ticket) { runtime.workflow(ticket) != held })
    list.each(ready, deliver(store, _))
    ready != []
  }
  case list.contains(delivered, True) {
    True -> deliver_all_but(app, held)
    False -> Nil
  }
}

/// Deliver one after the other until the switch has come that far.
fn deliver_until(
  app: Supplier,
  household: Household,
  far_enough: fn(Stage) -> Bool,
) -> Nil {
  let assert Ok(switch) = sales.stored_switch(app.stores.contracts, household)
  case option.map(switch, fn(switch) { far_enough(switch.stage) }) {
    Some(True) -> Nil
    Some(False) | None -> {
      let assert Ok(#(store, ticket)) =
        list.find_map(trial.stores(app), fn(store) {
          let assert Ok(ready) = runtime.ready(store, 1)
          list.first(ready) |> result.map(fn(ticket) { #(store, ticket) })
        })
      deliver(store, ticket)
      deliver_until(app, household, far_enough)
    }
  }
}

/// What the three contexts and the grid operator have of the household, without
/// its name and the time.
fn stands(place: Place, household: Household) {
  let supplier.Stores(contracts:, billing:, ..) = place.app.stores
  let assert Ok(switch) = sales.stored_switch(contracts, household)
  let assert Ok(periods) = sales.periods(contracts, household)
  let offers = {
    use offer <- list.map(["1", "2"])
    let assert Ok(offer) =
      sales.stored_offer(contracts, household, OfferId(offer))
    option.map(offer, fn(offer) { offer.standing })
  }
  let assert Ok(bills) = bills.bills(billing, household.id)
  let billed = {
    use #(month, billed) <- list.map(bills)
    let stage = case billed {
      bill.Waiting(_) -> "waiting"
      bill.Billed(stage: bill.Issued(_), ..) -> "issued"
      bill.Billed(stage: bill.Overdue(_), ..) -> "overdue"
      bill.Billed(stage: bill.Disputed, ..) -> "disputed"
      bill.Billed(stage: bill.Paid, ..) -> "paid"
    }
    #(month, bill.total(billed), stage)
  }
  let on = set.contains(grid.switched(place.grid), #(household, 1))
  let stage = option.map(switch, fn(switch) { switch.stage })
  #(stage, #(periods, offers, billed, on))
}
