//// The energy supplier: three contexts on one database, joined by
//// `supplier/links`.

import billing.{type Billing}
import billing/bill.{type Letter}
import billing/postgres as bills
import contracts.{type Contracts, type GridOrder}
import contracts/postgres as sales
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/otp/actor.{type StartResult}
import gleam/otp/static_supervisor.{type Supervisor} as supervisor
import gleam/result
import gleam/time/duration.{type Duration}
import metering.{type Metering}
import metering/postgres as meters
import metering/reading.{type Answer, type Refusal, Expect}
import pog
import shire/error.{type Declined, type Fault}
import shire/port.{type Postgres}
import shire/runtime.{type Outcome, type Store}
import supplier/grid.{type Reply}
import supplier/links.{type Context, Billing, Contracts, Metering}

pub type Supplier {
  Supplier(
    metering: Metering(Postgres),
    contracts: Contracts(Postgres),
    billing: Billing(Postgres),
    stores: Stores,
  )
}

/// A context's store delivers what the context sends, so each needs a worker.
pub type Stores {
  Stores(
    metering: Store(Postgres),
    contracts: Store(Postgres),
    billing: Store(Postgres),
  )
}

/// How long the three wait for people and for the calendar.
pub type Waits {
  Waits(metering: metering.Waits, contracts: contracts.Waits, to_pay: Duration)
}

pub fn waits() -> Waits {
  Waits(metering.waits(), contracts.waits(), billing.to_pay())
}

/// `post` sends a letter, and `order` gives the grid operator an order. They
/// answer `Ok` only once that is kept, under its ID, because the same letter or
/// order may come again.
pub fn open(
  pool: process.Name(pog.Message),
  waits: Waits,
  post post: fn(String, Letter) -> Result(Nil, Declined),
  order order: fn(String, GridOrder) -> Result(Reply, Declined),
) -> Result(Supplier, Fault) {
  let assert Ok(metering) = metering.new(meters.ports(), waits.metering)
  let assert Ok(contracts) = contracts.new(sales.ports(), waits.contracts)
  let assert Ok(billing) = billing.new(bills.ports(), waits.to_pay)
  use meter_store <- result.try(runtime.open(metering.definition, pool))
  use contract_store <- result.try(runtime.open(contracts.definition, pool))
  use bill_store <- result.try(runtime.open(billing.definition, pool))
  use bill_store <- result.try(
    runtime.connect(
      bill_store,
      billing.letters,
      one_at_a_time_by: fn(letter) { letter.household },
      to: fn(id, letter, _) { post(id, letter) },
    ),
  )
  use contract_store <- result.try(grid.connect(
    contract_store,
    contracts,
    order,
  ))
  let opened = Stores(meter_store, contract_store, bill_store)
  use stores <- result.map(
    list.try_fold(
      links.all(metering, contracts, billing),
      opened,
      fn(stores, join) {
        store(stores, join.from)
        |> runtime.link(join.link, to: store(opened, join.to))
        |> result.map(put(stores, join.from, _))
      },
    ),
  )
  Supplier(metering:, contracts:, billing:, stores:)
}

/// A worker for each context, under one supervisor.
pub fn start(app: Supplier, poll poll: Duration) -> StartResult(Supervisor) {
  let Stores(metering:, contracts:, billing:) = app.stores
  supervisor.new(supervisor.OneForOne)
  |> supervisor.add(runtime.supervised(metering, poll:))
  |> supervisor.add(runtime.supervised(contracts, poll:))
  |> supervisor.add(runtime.supervised(billing, poll:))
  |> supervisor.start
}

fn store(stores: Stores, of: Context) -> Store(Postgres) {
  case of {
    Metering -> stores.metering
    Contracts -> stores.contracts
    Billing -> stores.billing
  }
}

fn put(stores: Stores, of: Context, store: Store(Postgres)) -> Stores {
  case of {
    Metering -> Stores(..stores, metering: store)
    Contracts -> Stores(..stores, contracts: store)
    Billing -> Stores(..stores, billing: store)
  }
}

/// At the start of a month: expect a reading of each household with a meter, and
/// say what came of it. Run it as often as you like. A household is asked under
/// one ID for each month, so again it gets the first outcome and changes nothing,
/// and a household that is new since then is asked now.
pub fn expect_month(
  app: Supplier,
  month: Int,
) -> Result(List(#(String, Outcome(Answer, Refusal))), Fault) {
  use households <- result.try(meters.households(app.stores.metering))
  use household <- list.try_map(households)
  let id = "expect/" <> int.to_string(month) <> "/" <> household
  use #(_, outcome) <- result.map(runtime.submit(
    app.stores.metering,
    id,
    app.metering.reading,
    Expect(household, month),
  ))
  #(household, outcome)
}
