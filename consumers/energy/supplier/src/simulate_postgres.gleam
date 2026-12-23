//// A household tries a tariff on its real months, and nothing is written. Run
//// on the database that `DATABASE_URL` names, which `supplier/migrate` has
//// migrated: `gleam run -m simulate_postgres`.

import billing
import billing/account.{TariffStarted}
import billing/bill.{Heard}
import billing/postgres as billing_postgres
import billing/price
import contracts
import contracts/contract.{Begin}
import contracts/ids.{
  type Household, type TariffId, Household, OfferId, TariffId,
}
import contracts/month.{Month}
import contracts/offer.{Offer, Save, Saved, Terms, Used}
import contracts/postgres as contracts_postgres
import contracts/tariff.{Open, Prices}
import envoy
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import metering
import metering/meter.{Install}
import metering/postgres as metering_postgres
import metering/reading.{Correct, Estimated, Expect, Reading, Record}
import pog
import shire/port.{type Postgres}
import shire/runtime.{type Store, Accepted}
import shire/workflow.{type Address}
import supplier/simulate.{NoContract, NoReadings, NoTariff, simulate}

/// January 2025. The simulations are made in January 2026.
const january = 24_300

const now = Month(24_312)

pub fn main() -> Nil {
  let pool = process.new_name("simulate")
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let assert Ok(config) = pog.url_config(pool, url)
  let assert Ok(_) = pog.start(config)
  let db = pog.named_connection(pool)

  let assert Ok(meters) =
    metering.new(metering_postgres.ports(), metering.waits())
  let assert Ok(sales) =
    contracts.new(contracts_postgres.ports(), contracts.waits())
  let assert Ok(bills) = billing.new(billing_postgres.ports(), billing.to_pay())
  let assert Ok(metering) = runtime.open(meters.definition, pool)
  let assert Ok(contracts) = runtime.open(sales.definition, pool)
  let assert Ok(billing) = runtime.open(bills.definition, pool)

  let #(day, night) = #(TariffId("day"), TariffId("night"))
  submit(contracts, "day", sales.tariff, Open(day, Prices(30_000, 30_000, 900)))
  submit(
    contracts,
    "night",
    sales.tariff,
    Open(night, Prices(32_000, 18_000, 1100)),
  )
  let has = fn(household: Household, tariff) {
    let begin = Begin(household, tariff, Month(january))
    submit(contracts, "begin " <> household.id, sales.contract, begin)
  }
  let read = fn(household: Household, month, day_kwh, night_kwh) {
    let id = household.id <> " " <> int.to_string(month)
    let record = Record(household.id, month, day_kwh, night_kwh)
    submit(metering, id, meters.reading, record)
  }
  let install = fn(household: Household) {
    submit(metering, household.id, meters.meter, Install(household.id, True))
  }

  // Thirteen months, of which the oldest does not count and the newest but one
  // was corrected. Nobody read the newest, so it was estimated.
  let ana = Household("ana")
  install(ana)
  has(ana, day)
  read(ana, january - 1, 1300, 100)
  int.range(from: january, to: january + 11, with: Nil, run: fn(_, month) {
    read(ana, month, 200, 100)
  })
  let correct = Correct("ana", january + 10, 200, 160)
  submit(metering, "correct", meters.reading, correct)
  submit(metering, "expect", meters.reading, Expect("ana", january + 11))
  let assert Ok(due) = runtime.ready(metering, 100)
  list.filter(due, fn(ticket) { runtime.workflow(ticket) == "reading" })
  |> list.each(runtime.deliver(metering, _))
  let assert Ok([#(_, Reading(291, 105, Estimated, version: 1)), ..]) =
    metering_postgres.year(metering, "ana", before: now.count)

  // It is new, and has three months.
  let ben = Household("ben")
  install(ben)
  has(ben, night)
  list.each([january, january + 1, january + 2], read(ben, _, 0, 50))
  // It has a meter and no contract, and the other one the reverse.
  let eva = Household("eva")
  install(eva)
  read(eva, january, 200, 100)
  let tom = Household("tom")
  has(tom, day)

  let before = tables(db)
  let try = fn(household, tariff: TariffId) {
    simulate(metering:, contracts:, household:, tariff:, before: now)
  }
  let used = fn(months) {
    list.map(months, fn(month) { Used(Month(month), version: 1) })
  }
  let year = list.repeat(Nil, 12) |> list.index_map(fn(_, i) { january + i })
  // Ten months of 200 and 100 kWh, one of 200 and 160, and one of 291 and 105.
  let terms =
    Terms(
      night,
      present: 12 * 900 + 10 * 9000 + 10_800 + 11_880,
      offered: 12 * 1100 + 10 * 8200 + 9280 + 11_202,
      months: list.map(used(year), fn(used) {
        case used.month.count == january + 10 {
          True -> Used(..used, version: 2)
          False -> used
        }
      }),
    )
  assert try(ana, night) == Ok(terms)
  assert try(ben, day)
    == Ok(Terms(
      day,
      present: 3 * { 1100 + 900 },
      offered: 3 * { 900 + 1500 },
      months: used([january, january + 1, january + 2]),
    ))
  assert try(eva, night) == Error(NoContract)
  assert try(tom, night) == Error(NoReadings)
  assert try(ana, TariffId("none")) == Error(NoTariff)
  assert tables(db) == before
  io.println(
    "simulate: two households tried a tariff, three could not, and no table of the three contexts changed",
  )

  let first = OfferId("first")
  let assert Ok(#(_, Accepted(Saved))) =
    runtime.submit(contracts, "save", sales.offer, Save(ana, first, terms))
  assert contracts_postgres.stored_offer(contracts, ana, first)
    == Ok(Some(Offer(terms, Saved)))
  assert tables(db) != before

  // What it is billed for these months on PostgreSQL.
  submit(
    billing,
    "tariff",
    bills.account,
    TariffStarted("ana", january, price.Tariff("day", 30_000, 30_000, 900)),
  )
  let assert Ok(months) =
    metering_postgres.year(metering, "ana", before: now.count)
  list.each(months, fn(read) {
    let #(month, Reading(day, night, _, version)) = read
    let heard = Heard("ana", month, price.Use(day, night, version))
    submit(billing, int.to_string(month), bills.bill, heard)
  })
  let assert Ok(billed) = billing_postgres.bills(billing, "ana")
  assert int.sum(list.map(billed, fn(month) { bill.total(month.1) }))
    == terms.present
  io.println(
    "simulate: one saved it as an offer, and the present total is what billing billed for the same months",
  )
}

fn submit(
  store: Store(Postgres),
  id: String,
  address: Address(command, answer, refusal),
  command: command,
) -> Nil {
  let assert Ok(#(_, Accepted(_))) = runtime.submit(store, id, address, command)
  Nil
}

/// Every row of every table that the three contexts have.
fn tables(db: pog.Connection) -> List(#(String, String)) {
  let assert Ok(pog.Returned(rows: names, ..)) =
    pog.query(
      "SELECT format('%I.%I', schemaname, tablename) FROM pg_tables
       WHERE schemaname IN ('metering', 'contracts', 'billing') ORDER BY 1",
    )
    |> pog.returning(decode.at([0], decode.string))
    |> pog.execute(db)
  use name <- list.map(names)
  let assert Ok(pog.Returned(rows: [rows], ..)) =
    pog.query(
      "SELECT coalesce(string_agg(t::text, E'\n' ORDER BY t::text), '') FROM "
      <> name
      <> " t",
    )
    |> pog.returning(decode.at([0], decode.string))
    |> pog.execute(db)
  #(name, rows)
}
