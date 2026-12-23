//// The three contexts in memory: `gleam run -m supplier_memory`.

import billing
import billing/bill.{
  Answered, Billed, CannotTell, Changed, Confirmed, Dispute, Disputed, Heard,
  Issued, Line, Overdue,
}
import billing/memory as books
import billing/price.{Use}
import contracts
import contracts/contract.{Begin}
import contracts/ids.{Household, TariffId}
import contracts/memory as sales
import contracts/month.{Month}
import contracts/tariff.{Open, Prices}
import gleam/bool
import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import metering
import metering/memory as meters
import metering/meter.{Install}
import metering/reading.{
  Confirm, Correct, Corrected, Known, Missing, Reading, Record,
}
import shire/context.{type Definition}
import shire/port.{type Memory}
import shire/runtime.{type Store}
import shire/schedule.{type Commit, type Run, Settle, Submit}
import shire/simulation.{type Simulation}
import supplier/links

/// January 1970, when the clock of a memory store starts.
const jan = 23_640

const feb = 23_641

type World {
  World(meters: meters.Meters, contracts: sales.Books, books: books.Books)
}

pub fn main() -> Nil {
  let sim = joined()
  once_each(sim)
  any_order(sim)
}

fn joined() -> Simulation(World) {
  let assert Ok(metering) = metering.new(meters.ports(), metering.waits())
  let assert Ok(contracts) = contracts.new(sales.ports(), contracts.waits())
  let assert Ok(billing) = billing.new(books.ports(), billing.to_pay())
  let meter_store = kept(metering.definition, meters.no_meters())
  let assert Ok(#(meter_store, _)) =
    runtime.submit(meter_store, "h1", metering.meter, Install("h1", False))
  let contract_store = kept(contracts.definition, sales.empty())
  let flat = TariffId("flat")
  let open = Open(flat, Prices(day: 30_000, night: 30_000, monthly_fee: 1000))
  let assert Ok(#(contract_store, _)) =
    runtime.submit(contract_store, "flat", contracts.tariff, open)
  let bill_store = kept(billing.definition, books.no_books())
  let reading = fn(id, command) {
    simulation.call(id, metering.reading, command)
  }
  let bill = fn(id, command) { simulation.call(id, billing.bill, command) }
  let assert Ok(sim) =
    simulation.new(
      world: World(meters.no_meters(), sales.empty(), books.no_books()),
      contexts: [
        simulation.context(meter_store, fn(world, store) {
          World(..world, meters: runtime.data(store))
        }),
        simulation.context(contract_store, fn(world, store) {
          World(..world, contracts: runtime.data(store))
        }),
        simulation.context(bill_store, fn(world, store) {
          World(..world, books: runtime.data(store))
        }),
      ],
      links: [
        simulation.outside(billing.letters),
        simulation.outside(contracts.grid),
        ..list.map(links.all(metering, contracts, billing), fn(join) {
          join.link
        })
      ],
      calls: [
        simulation.call(
          "begin",
          contracts.contract,
          Begin(Household("h1"), flat, Month(jan)),
        ),
        reading("jan", Record("h1", jan, 210, 100)),
        reading("fixed", Correct("h1", jan, 190, 100)),
        bill("dispute", Dispute("h1", jan)),
        reading("seen", Confirm("h1", jan)),
        // Metering does not have this month.
        bill("feb", Heard("h1", feb, Use(1, 1, 1))),
        bill("dispute feb", Dispute("h1", feb)),
      ],
      always: fn(_) { Ok(Nil) },
      idle: fn(_) { Ok(Nil) },
      settled:,
    )
  sim
}

fn kept(
  definition: Definition(Memory(data)),
  data: data,
) -> Store(Memory(data)) {
  runtime.checked(runtime.memory(definition, data))
}

/// Each listener has the newest version of every month, and no bill waits for
/// ever.
fn settled(world: World) -> Result(Nil, String) {
  use _ <- result.try({
    use #(key, month) <- list.try_each(dict.to_list(world.meters.months))
    case month {
      Missing -> Error("nobody read a month, and nobody estimated it")
      Known(Reading(day, night, _, version), _) -> {
        let used =
          result.map(dict.get(world.books.bills, key), fn(bill) { bill.used })
        use <- bool.guard(
          known(world, key) != Ok(version),
          Error("contracts does not have the newest version"),
        )
        use <- bool.guard(
          used != Ok(Use(day, night, version)),
          Error("billing does not have the newest use"),
        )
        Ok(Nil)
      }
    }
  })
  use bill <- list.try_each(dict.values(world.books.bills))
  case bill {
    Billed(stage: Disputed, ..) -> Error("a dispute got no answer")
    Billed(stage: Issued(_), ..) -> Error("an open bill was forgotten")
    _ -> Ok(Nil)
  }
}

/// The version of the month that contracts has.
fn known(world: World, key: #(String, Int)) -> Result(Int, Nil) {
  let file = sales.file(world.contracts, Household(key.0))
  dict.get(file.versions, Month(key.1))
}

/// The month is recorded, sent once more under the same ID, and corrected.
fn once_each(sim: Simulation(World)) -> Nil {
  let assert Ok(run) =
    simulation.run(sim, [
      Submit("begin"),
      Submit("jan"),
      Submit("jan"),
      Settle,
      Submit("fixed"),
      Settle,
    ])
  let key = #("h1", jan)
  assert dict.get(run.world.meters.months, key)
    == Ok(Known(Reading(190, 100, Corrected, 2), False))
  assert known(run.world, key) == Ok(2)
  let assert Ok(Billed(Use(190, 100, 2), lines, 0, Overdue(_))) =
    dict.get(run.world.books.bills, key)
  assert lines == [Line(1, "flat", 10_300), Line(2, "flat", -600)]
  let heard = fn(context) {
    list.count(commits(run), fn(c) {
      c.context == context && !c.again && string.starts_with(c.command, "Heard")
    })
  }
  assert heard("contracts") == 2
  assert heard("billing") == 2
  io.println(
    "memory: a month that was recorded, recorded again under the same ID and corrected reached each listener as two events",
  )
}

/// Whatever is repeated, stopped half way or overtaken, each listener ends with
/// the newest version of what was recorded, and each dispute with an answer.
fn any_order(sim: Simulation(World)) -> Nil {
  let runs = {
    use seed <- list.map(list.index_map(list.repeat(Nil, 300), fn(_, n) { n }))
    case simulation.explore(sim, seed, 30) {
      Ok(run) -> run
      Error(failure) -> panic as schedule.show(failure)
    }
  }
  let count = fn(met: fn(Commit) -> Bool) {
    list.count(runs, fn(run) { list.any(commits(run), met) })
  }
  let overtaken = count(fn(c) { c.outcome == "refused Outdated" })
  let answered = fn(month, verdict) {
    let command = string.inspect(Answered("h1", month, verdict))
    count(fn(c) { c.command == command })
  }
  let verdicts = [
    answered(jan, Confirmed),
    answered(jan, Changed(2)),
    answered(jan, CannotTell),
    answered(feb, CannotTell),
  ]
  // Runs that never came to these would prove nothing.
  assert overtaken > 0
  assert list.all(verdicts, fn(runs) { runs > 0 })
  io.println(
    "memory: 300 schedules, in "
    <> int.to_string(overtaken)
    <> " of which a correction came first; a dispute was confirmed, changed, given up and about an unknown month in "
    <> string.join(list.map(verdicts, int.to_string), ", "),
  )
}

fn commits(run: Run(World)) -> List(Commit) {
  list.flat_map(run.trace, fn(frame) { frame.commits })
}
