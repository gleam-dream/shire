//// The ports on PostgreSQL do what those in memory do, and the tables refuse what
//// a wrong port would write. Run in the database that `DATABASE_URL` names, with
//// this package's migrations and no rows: see `consumers/energy/run.sh`.

import contracts.{Ports}
import contracts/formats
import contracts/ids.{type TariffId, TariffId}
import contracts/memory
import contracts/month.{type Month}
import contracts/offer
import contracts/postgres
import contracts/switch
import envoy
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import pog
import scenario
import shire/conformance
import shire/port
import shire/runtime

pub fn main() -> Nil {
  let pool = process.new_name("contracts")
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let assert Ok(config) = pog.url_config(pool, url)
  let assert Ok(_) = pog.start(config)
  same(pool)
  careless(pool)
  right_rows(pool)
  wrong_rows(pool)
}

fn same(pool: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = contracts.new(postgres.ports(), scenario.waits())
  let assert Ok(store) = runtime.open(app.definition, pool)
  let assert Ok(model) = contracts.new(memory.ports(), scenario.waits())
  let #(steps, expected) = list.unzip(scenario.steps(app))
  let #(model_steps, _) = list.unzip(scenario.steps(model))
  let came =
    conformance.run(
      postgres: conformance.side(runtime.checked(store), stored, steps),
      memory: conformance.side(
        runtime.checked(runtime.memory(model.definition, memory.empty())),
        kept,
        model_steps,
      ),
    )
  case came {
    Error(difference) -> panic as difference
    Ok(came) -> {
      list.index_map(list.zip(came, expected), fn(pair, at) {
        let #(came, expected) = pair
        case string.starts_with(came, expected) {
          True -> Nil
          False -> panic as string.inspect(#(at, came, expected))
        }
      })
      io.println(
        "contracts: both stores came to the same after each of "
        <> string.inspect(list.length(came))
        <> " steps",
      )
    }
  }
}

fn careless(pool: process.Name(pog.Message)) -> Nil {
  let ports =
    Ports(
      ..postgres.ports(),
      contract: port.postgres(
        load: fn(db, c) {
          use #(_, tariff) <- result.map(postgres.load_contract(db, c))
          #(None, tariff)
        },
        save: postgres.save_contract,
      ),
      offer: port.postgres(
        load: fn(db, c) {
          use #(offer, facts) <- result.map(postgres.load_offer(db, c))
          #(offer, offer.Facts(..facts, next_switch: Some(1)))
        },
        save: postgres.save_offer,
      ),
    )
  let assert Ok(app) = contracts.new(ports, contracts.waits())
  let assert Ok(store) = runtime.open(app.definition, pool)
  scenario.careless(app, store)
  io.println(
    "contracts: the constraints refuse for a port that forgets to look",
  )
}

/// The table takes the row of every stage, also of those that the steps do not
/// come to.
fn right_rows(pool: process.Name(pog.Message)) -> Nil {
  use stage <- list.each(scenario.stages())
  let row = formats.stage_row(stage)
  let month = fn(month) {
    pog.nullable(pog.int, option.map(month, fn(month: Month) { month.count }))
  }
  let assert Ok(pog.Returned(count: 1, ..)) =
    pog.query(
      "UPDATE contracts.switches SET stage = $1, cents = $2, overdue = $3,
        starts = $4 WHERE household = 'clear'",
    )
    |> pog.parameter(pog.text(row.stage))
    |> pog.parameter(pog.nullable(pog.int, row.cents))
    |> pog.parameter(month(row.overdue))
    |> pog.parameter(month(row.starts))
    |> pog.execute(pog.named_connection(pool))
    as row.stage
}

/// The tables take no row that is no stage and no standing.
fn wrong_rows(pool: process.Name(pog.Message)) -> Nil {
  let switches = "UPDATE contracts.switches SET "
  let offers = "UPDATE contracts.offers SET "
  [
    #(switches <> "stage = 'active', starts = NULL", "switch_stage"),
    #(switches <> "stage = 'asking', starts = 24312", "switch_stage"),
    #(switches <> "stage = 'review debt', cents = NULL", "switch_stage"),
    #(switches <> "stage = 'review payment', overdue = NULL", "switch_stage"),
    #(switches <> "stage = 'paused'", "switch_stage"),
    #(switches <> "number = 9", "switches_household_number_fkey"),
    #(offers <> "standing = 'accepted', switch = NULL", "offer_standing"),
    #(offers <> "standing = 'saved', switch = 9", "offer_standing"),
    #(offers <> "standing = 'lost'", "offer_standing"),
  ]
  |> list.each(fn(row) {
    let #(write, constraint) = row
    let assert Error(pog.ConstraintViolated(constraint: broken, ..)) =
      pog.query(write) |> pog.execute(pog.named_connection(pool))
      as write
    assert broken == constraint as write
  })
  io.println("contracts: the tables take each stage and nothing that is none")
}

/// All that the tables hold, in one form for both: the tariffs, each household,
/// and the switches that are open.
fn stored(store) {
  let tariffs = {
    use id <- list.map(tariffs())
    let assert Ok(tariff) = postgres.stored_tariff(store, id)
    tariff
  }
  let households = {
    use household <- list.map(scenario.households())
    let assert Ok(periods) = postgres.periods(store, household)
    let assert Ok(versions) = postgres.versions(store, household)
    let assert Ok(switch) = postgres.stored_switch(store, household)
    let offers = {
      use id <- list.map([scenario.first, scenario.second])
      let assert Ok(offer) = postgres.stored_offer(store, household, id)
      offer
    }
    #(periods, versions, offers, switch)
  }
  let assert Ok(waiting) = postgres.open_switches(store)
  #(tariffs, households, waiting)
}

fn kept(store) {
  let books: memory.Books = runtime.data(store)
  let tariffs = {
    use id <- list.map(tariffs())
    dict.get(books.tariffs, id) |> option.from_result
  }
  let households = {
    use household <- list.map(scenario.households())
    let file = memory.file(books, household)
    let versions =
      dict.to_list(file.versions)
      |> list.sort(fn(a, b) { int.compare({ a.0 }.count, { b.0 }.count) })
    let offers = {
      use id <- list.map([scenario.first, scenario.second])
      dict.get(file.offers, id) |> option.from_result
    }
    #(file.periods, versions, offers, file.switch)
  }
  let waiting =
    list.filter_map(scenario.households(), fn(household) {
      case memory.file(books, household).switch {
        Some(latest) ->
          case switch.is_open(latest.stage) {
            True -> Ok(#(household, latest))
            False -> Error(Nil)
          }
        None -> Error(Nil)
      }
    })
    |> list.sort(fn(a, b) { string.compare({ a.0 }.id, { b.0 }.id) })
  #(tariffs, households, waiting)
}

fn tariffs() -> List(TariffId) {
  [scenario.night, TariffId("old"), TariffId("none")]
}
