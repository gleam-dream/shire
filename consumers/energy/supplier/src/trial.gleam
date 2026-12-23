//// What the programs about failures share. Each has a database of its own, which
//// `DATABASE_URL` names and `supplier/migrate` has migrated.

import billing/bill.{type Bill}
import billing/postgres as bills
import contracts/contract.{Begin}
import contracts/ids.{Household, TariffId}
import contracts/month.{Month}
import contracts/tariff.{Open, Prices}
import envoy
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option}
import gleam/order
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import metering/meter.{Install}
import metering/postgres as meters
import metering/reading
import pog
import shire/port.{type Postgres}
import shire/runtime.{type Store, Accepted}
import shire/workflow.{type Address}
import supplier.{type Supplier, Stores}
import supplier/grid.{Later}

/// January and February 2026.
pub const jan = 24_312

pub const feb = 24_313

pub fn pool() -> process.Name(pog.Message) {
  let name = process.new_name("trial")
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let assert Ok(config) = pog.url_config(name, url)
  let assert Ok(_) = pog.start(config |> pog.pool_size(16))
  name
}

/// The grid operator takes each order and never answers.
pub fn open(pool: process.Name(pog.Message)) -> Supplier {
  let assert Ok(app) =
    supplier.open(
      pool,
      supplier.waits(),
      post: fn(_, _) { Ok(Nil) },
      order: fn(_, _) { Ok(Later) },
    )
  app
}

pub fn stores(app: Supplier) -> List(Store(Postgres)) {
  [app.stores.metering, app.stores.contracts, app.stores.billing]
}

/// Do `then` while a worker delivers for each of the stores.
pub fn working(stores: List(Store(Postgres)), then: fn() -> a) -> a {
  let workers = {
    use store <- list.map(stores)
    let assert Ok(worker) =
      runtime.start(store, poll: duration.milliseconds(20))
    worker.data
  }
  let value = then()
  list.each(workers, fn(worker) {
    let assert Ok(Nil) = runtime.stop(worker)
  })
  value
}

pub fn accepted(
  store: Store(m),
  id: String,
  address: Address(c, a, r),
  command: c,
) -> Nil {
  let assert Ok(#(_, Accepted(_))) = runtime.submit(store, id, address, command)
    as id
  Nil
}

/// The household has a meter, and pays 30 cents a kWh from January on. It ends
/// when billing knows of it, so contracts needs a worker.
pub fn moves_in(app: Supplier, household: String) -> Nil {
  let Stores(metering:, contracts:, billing:) = app.stores
  let flat = TariffId("flat")
  let prices = Prices(day: 30_000, night: 30_000, monthly_fee: 1000)
  accepted(contracts, "flat", app.contracts.tariff, Open(flat, prices))
  let install = Install(household, False)
  accepted(metering, household <> "/meter", app.metering.meter, install)
  let begin = Begin(Household(household), flat, Month(jan))
  accepted(contracts, household <> "/begin", app.contracts.contract, begin)
  use <- eventually("billing knows the tariff of " <> household)
  runtime.read(billing, bills.is_known(_, household)) == Ok(True)
}

pub fn month(
  app: Supplier,
  household: String,
  month: Int,
) -> Option(reading.Month) {
  let assert Ok(month) =
    runtime.read(app.stores.metering, meters.month(_, household, month))
  month
}

pub fn bill(app: Supplier, household: String, month: Int) -> Option(Bill) {
  let assert Ok(bill) =
    runtime.read(app.stores.billing, bills.bill(_, household, month))
  bill
}

/// Work until nothing waits anywhere. Nothing may be paused, and every question
/// has its answer then.
pub fn settle(app: Supplier) -> Nil {
  use <- working(stores(app))
  eventually("nothing waits", fn() {
    list.all(stores(app), fn(store) {
      let assert Ok(backlog) = runtime.backlog(store)
      assert backlog.paused == 0
      backlog.pending == 0
    })
  })
  assert runtime.unanswered(app.stores.billing, app.billing.doubts) == Ok([])
}

/// How many turns a workflow has recorded. An application has no need to ask.
pub fn turns(
  pool: process.Name(pog.Message),
  context: String,
  workflow: String,
) -> Int {
  let assert Ok(pog.Returned(rows: [count], ..)) =
    pog.query(
      "SELECT count(*) FROM " <> context <> ".shire_journal WHERE machine = $1",
    )
    |> pog.parameter(pog.text(workflow))
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(pog.named_connection(pool))
  count
}

pub fn execute(pool: process.Name(pog.Message), statement: String) -> Nil {
  let assert Ok(_) =
    pog.query(statement) |> pog.execute(pog.named_connection(pool))
  Nil
}

/// Wait at most twenty seconds until it holds.
pub fn eventually(what: String, holds: fn() -> Bool) -> Nil {
  wait(
    what,
    holds,
    timestamp.add(timestamp.system_time(), duration.seconds(20)),
  )
}

fn wait(what: String, holds: fn() -> Bool, until: Timestamp) -> Nil {
  use <- bool.guard(holds(), Nil)
  case timestamp.compare(timestamp.system_time(), until) {
    order.Lt -> {
      process.sleep(20)
      wait(what, holds, until)
    }
    order.Eq | order.Gt -> panic as { "not after twenty seconds: " <> what }
  }
}
