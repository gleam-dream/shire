//// A listener that comes late, goes and comes back:
//// `gleam run -m late_listener_postgres`. `payment_overdue` is linked to
//// contracts only when bills are overdue already. The operator is told at each
//// step who hears it, and the past comes from billing's own table.

import billing
import billing/account.{TariffStarted}
import billing/bill.{Heard, Overdue, Pay}
import billing/postgres as bills
import billing/price.{Tariff, Use}
import contracts
import contracts/contract.{Begin}
import contracts/ids.{Household, OfferId, TariffId}
import contracts/month.{Month}
import contracts/offer.{Accept, Save, Terms, Used}
import contracts/postgres as sales
import contracts/switch.{type Stage, AwaitingBoth, Checking}
import contracts/tariff.{Open, Prices}
import gleam/bool
import gleam/erlang/process.{type Name}
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/time/duration
import metering
import metering/postgres as meters
import pog
import shire/error.{Obsolete}
import shire/event.{Announced, Imported}
import shire/port.{type Postgres}
import shire/runtime.{type Store}
import supplier.{type Supplier, Stores, Supplier}
import supplier/grid.{Later}
import trial.{accepted, eventually, jan, turns}

/// What `event.overview` says of contracts as a subscriber.
type Listener {
  Listener(linked: Bool, ended: Bool, waiting: Int)
}

pub fn main() -> Nil {
  let pool = trial.pool()
  let before = apart(pool)
  let overview = fn() { subscribers(before) }

  // Nobody hears that three bills are overdue, and one of them is paid.
  starts_a_switch(before, "h1")
  list.each(["h1", "h2", "h3"], is_billed(before, _))
  deliver(before.stores.contracts, "switch")
  deliver(before.stores.billing, "bill")
  deliver(before.stores.billing, "payment_overdue")
  assert list.map(["h1", "h2", "h3"], is_overdue(before, _))
    == [True, True, True]
  assert uncopied(before) == 0
  assert heard(pool) == 1
  let pay = Pay("h3", jan, "by bank", 10_000)
  accepted(before.stores.billing, "h3 pays", before.billing.bill, pay)
  assert overview() == []
  assert stage(before) == Some(Checking(AwaitingBoth, overdue: None))
  io.println("late listener: three bills were overdue, and nobody heard of it")

  // The next release joins the contexts. It hears what comes from now on.
  let app = joined(pool)
  assert subscribers(app) == [Listener(linked: True, ended: False, waiting: 0)]
  assert overview() == [Listener(linked: False, ended: False, waiting: 0)]
  trial.working([app.stores.billing], fn() {
    is_billed(app, "h4")
    eventually("contracts hears of the fourth", fn() { heard(pool) == 2 })
  })
  assert stage(app) == Some(Checking(AwaitingBoth, overdue: None))

  // What is still overdue comes from the table, and what came live is known.
  assert import_past(app) == Ok(Imported(queued: 2, known: 1))
  assert subscribers(app) == [Listener(linked: True, ended: False, waiting: 2)]
  assert import_past(app) == Ok(Imported(queued: 0, known: 3))
  use <- trial.working([app.stores.billing])
  eventually("contracts hears of the past", fn() { heard(pool) == 4 })
  assert stage(app) == Some(Checking(AwaitingBoth, overdue: Some(Month(jan))))
  io.println(
    "late listener: the past came from the table, once, and the open switch knows of the bill",
  )

  // The operator ends it. Neither this process nor a new one brings it back.
  let #(billing, overdue) = #(app.stores.billing, app.billing.payment_overdue)
  assert event.unsubscribe(billing, overdue, "contracts") == Ok(Nil)
  assert event.unsubscribe(billing, overdue, "contracts") == Error(Obsolete)
  let again = joined(pool)
  assert subscribers(again) == [Listener(linked: True, ended: True, waiting: 0)]
  is_billed(app, "h5")
  eventually("the event is over", fn() {
    is_overdue(app, "h5") && uncopied(app) == 0
  })
  assert import_past(app) == Error(Obsolete)
  assert heard(pool) == 4
  io.println("late listener: it was ended, and heard nothing more")

  assert event.resubscribe(billing, overdue, "contracts") == Ok(Nil)
  assert import_past(app) == Ok(Imported(queued: 1, known: 3))
  eventually("contracts hears of the fifth", fn() { heard(pool) == 5 })
  eventually("nothing waits for it", fn() {
    subscribers(app) == [Listener(linked: True, ended: False, waiting: 0)]
  })
  io.println("late listener: it began again, and the import closed the gap")
}

/// The three contexts, and nothing passes between them.
fn apart(pool: Name(pog.Message)) -> Supplier {
  let assert Ok(metering) = metering.new(meters.ports(), metering.waits())
  let assert Ok(contracts) = contracts.new(sales.ports(), contracts.waits())
  let assert Ok(billing) = billing.new(bills.ports(), duration.seconds(0))
  let assert Ok(meters) = runtime.open(metering.definition, pool)
  let assert Ok(sales) = runtime.open(contracts.definition, pool)
  let assert Ok(bills) = runtime.open(billing.definition, pool)
  Supplier(
    metering:,
    contracts:,
    billing:,
    stores: Stores(meters, sales, bills),
  )
}

/// As `trial.open`, but a bill is overdue as soon as it is sent.
fn joined(pool: Name(pog.Message)) -> Supplier {
  let assert Ok(app) =
    supplier.open(
      pool,
      supplier.Waits(..supplier.waits(), to_pay: duration.seconds(0)),
      post: fn(_, _) { Ok(Nil) },
      order: fn(_, _) { Ok(Later) },
    )
  app
}

fn starts_a_switch(app: Supplier, household: String) -> Nil {
  let store = app.stores.contracts
  let #(flat, night) = #(TariffId("flat"), TariffId("night"))
  let #(household, offer) = #(Household(household), OfferId("1"))
  let open = Open(flat, Prices(30_000, 30_000, 1000))
  accepted(store, "flat", app.contracts.tariff, open)
  let open = Open(night, Prices(30_000, 18_000, 1000))
  accepted(store, "night", app.contracts.tariff, open)
  let begin = Begin(household, flat, Month(jan))
  accepted(store, "begin", app.contracts.contract, begin)
  let save =
    Save(household, offer, Terms(night, 10_000, 8800, [Used(Month(jan), 1)]))
  accepted(store, "save", app.contracts.offer, save)
  accepted(store, "accept", app.contracts.offer, Accept(household, offer))
}

/// For January, and the bill is due at once. Billing is told the tariff here,
/// since contracts cannot tell it before they are joined.
fn is_billed(app: Supplier, household: String) -> Nil {
  let tariff =
    TariffStarted(household, jan, Tariff("flat", 30_000, 30_000, 1000))
  accepted(
    app.stores.billing,
    household <> "/tariff",
    app.billing.account,
    tariff,
  )
  let january = Heard(household, jan, Use(200, 100, 1))
  accepted(app.stores.billing, household, app.billing.bill, january)
}

fn is_overdue(app: Supplier, household: String) -> Bool {
  case trial.bill(app, household, jan) {
    Some(bill.Billed(stage: Overdue(_), ..)) -> True
    _ -> False
  }
}

/// A worker starts only if every outlet is connected, so this does its work.
fn deliver(store: Store(Postgres), what: String) -> Nil {
  let assert Ok(ready) = runtime.ready(store, 100)
  use ticket <- list.each(ready)
  use <- bool.guard(runtime.workflow(ticket) != what, Nil)
  let assert Ok(_) = runtime.deliver(store, ticket)
  Nil
}

fn subscribers(app: Supplier) -> List(Listener) {
  let assert Ok([Announced(subscribers:, ..)]) =
    event.overview(app.stores.billing)
  use one <- list.map(subscribers)
  assert #(one.name, one.listener) == #("contracts", "contracts.switch")
  Listener(one.linked, one.ended != None, one.queued.pending)
}

/// The events of which no worker has made the copies.
fn uncopied(app: Supplier) -> Int {
  let assert Ok([overdue]) = event.overview(app.stores.billing)
  overdue.queued.pending
}

fn import_past(app: Supplier) {
  event.import_past(
    app.stores.billing,
    app.billing.payment_overdue,
    "contracts",
    page: bills.overdue,
  )
}

/// What the switches were told: that the one began, and each bill.
fn heard(pool: Name(pog.Message)) -> Int {
  turns(pool, "contracts", "switch")
}

fn stage(app: Supplier) -> Option(Stage) {
  let assert Ok(switch) =
    sales.stored_switch(app.stores.contracts, Household("h1"))
  option.map(switch, fn(switch) { switch.stage })
}
