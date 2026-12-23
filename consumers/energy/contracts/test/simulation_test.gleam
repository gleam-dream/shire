//// The context alone, under many orders of what may happen. Its outlets are
//// open: what billing, the meter and the grid operator say are calls that a
//// schedule may make at any time, also before they are asked, or never.

import contracts.{type Contracts}
import contracts/contract.{Begin}
import contracts/ids.{Household, OfferId, TariffId}
import contracts/memory.{type Books, type File}
import contracts/month.{Month}
import contracts/offer.{Accept, Accepted, Discard, Save, Saved, Terms, Used}
import contracts/switch.{
  Active, Approve, Checking, Clear, DebtAnswered, GridAccepted, GridAnswered,
  GridRefused, GridTooLate, GridUndone, Large, MeterAnswered, PaymentOverdue,
  Ready, Reject, Review, Reviewed, Small, Switch, Unable, Unclear, Withdraw,
}
import contracts/tariff.{Open, Prices}
import contracts/usage.{Heard}
import gleam/bool
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/string
import shire/port.{type Memory}
import shire/runtime.{type Store}
import shire/schedule.{type Run}
import shire/simulation.{type Simulation, call}
import shire/workflow.{type Address}

const h = Household("h1")

/// The clock of a memory store starts with 1970.
const january = Month(23_640)

/// An ID is used once, so a command that came too early is spent. So the orders
/// begin at three places: with nothing, with a switch that checks, and with one
/// that has asked the grid operator.
pub fn every_order_keeps_the_rules_test() {
  let runs = {
    use past <- list.flat_map([Nothing, Asked, AtTheGrid])
    let sim = simulate(memory.ports(), past)
    use runs, seed <- int.range(0, 300, [])
    case simulation.explore(sim, seed, 40) {
      Ok(run) -> [run, ..runs]
      Error(failure) -> panic as schedule.show(failure)
    }
  }
  // Runs that never got there prove nothing.
  use outcome <- list.each([
    "accepted Checking", "accepted Review(SmallDebt", "accepted Review(LatePay",
    "accepted AskingGrid(Switching(GoOn", "accepted AskingGrid(Switching(Take",
    "accepted AskingGrid(Undoing", "accepted Unclear(Switching",
    "accepted Unclear(Undoing", "accepted Scheduled", "accepted Fixed",
    "accepted Active", "accepted Refused(LargeDebt",
    "accepted Refused(NoNightMeter", "accepted Refused(Rejected",
    "accepted Refused(NotReviewed", "accepted Refused(ByGrid",
    "accepted Withdrawn", "accepted Outdated", "accepted Expired",
    "accepted Accepted(2)", "refused MonthsCorrected", "refused SwitchOpen",
    "refused AnotherNumber",
  ])
  assert list.any(runs, came_to(_, outcome)) as outcome
}

fn came_to(run: Run(w), outcome: String) -> Bool {
  use frame <- list.any(run.trace)
  use commit <- list.any(frame.commits)
  string.starts_with(commit.outcome, outcome)
}

type Past {
  Nothing
  Asked
  AtTheGrid
}

fn simulate(
  ports: contracts.Ports(Memory(Books)),
  past: Past,
) -> Simulation(File) {
  let assert Ok(app) = contracts.new(ports, contracts.waits())
  let store = runtime.memory(app.definition, memory.empty()) |> runtime.checked
  let store = {
    use store, id <- list.fold(["day", "past", "night", "sun"], store)
    let open = Open(TariffId(id), Prices(30_000, 18_000, 900))
    submit(store, "open " <> id, app.tariff, open)
  }
  let accepted = fn() {
    let store =
      store
      |> submit(
        "past saved",
        app.offer,
        Save(h, OfferId("past"), terms("past")),
      )
      |> submit("past accepted", app.offer, Accept(h, OfferId("past")))
    let assert Ok([start]) = runtime.ready(store, 1)
    let assert Ok(#(store, _)) = runtime.deliver(store, start)
    store
  }
  let store = case past {
    Nothing -> store
    Asked -> accepted()
    AtTheGrid ->
      accepted()
      |> submit("past debt", app.switch, DebtAnswered(h, 1, Clear))
      |> submit("past meter", app.switch, MeterAnswered(h, 1, Ready))
  }
  let assert Ok(sim) =
    simulation.new(
      world: memory.file(memory.empty(), h),
      contexts: [
        simulation.context(store, fn(_, store) {
          memory.file(runtime.data(store), h)
        }),
      ],
      links: [
        simulation.outside(app.debt),
        simulation.outside(app.meter),
        simulation.outside(app.grid),
      ],
      calls: calls(app),
      always:,
      idle:,
      settled:,
    )
  sim
}

fn submit(
  store: Store(mode),
  id: String,
  address: Address(c, a, r),
  command: c,
) -> Store(mode) {
  let assert Ok(#(store, runtime.Accepted(_))) =
    runtime.submit(store, id, address, command)
  store
}

fn terms(tariff: String) -> offer.Terms {
  Terms(TariffId(tariff), present: 900, offered: 800, months: [Used(january, 1)])
}

fn calls(app: Contracts(mode)) -> List(simulation.Call) {
  let hear = fn(version) {
    let id = "january " <> int.to_string(version)
    call(id, app.use_known, Heard(h, january, version))
  }
  let offered = fn(tariff) {
    let id = OfferId(tariff)
    [
      call(tariff <> " saved", app.offer, Save(h, id, terms(tariff))),
      call(tariff <> " accepted", app.offer, Accept(h, id)),
      call(tariff <> " discarded", app.offer, Discard(h, id)),
    ]
  }
  let switch = fn(number) {
    use command <- list.map([
      DebtAnswered(h, number, Clear),
      DebtAnswered(h, number, Small(500)),
      DebtAnswered(h, number, Large(90_000)),
      MeterAnswered(h, number, Ready),
      MeterAnswered(h, number, Unable),
      Reviewed(h, number, Approve),
      Reviewed(h, number, Reject),
      GridAnswered(h, number, GridAccepted),
      GridAnswered(h, number, GridRefused),
      GridAnswered(h, number, GridUndone),
      GridAnswered(h, number, GridTooLate),
      Withdraw(h, number),
    ])
    call(string.inspect(command), app.switch, command)
  }
  list.flatten([
    [
      call("begin", app.contract, Begin(h, TariffId("day"), january)),
      call("overdue", app.switch, PaymentOverdue(h, january)),
      hear(1),
      hear(2),
    ],
    offered("night"),
    offered("sun"),
    switch(1),
    switch(2),
  ])
}

// --- the rules -------------------------------------------------------------

/// Each offer has a tariff of its own here, so a period tells which switch made
/// it. A month has one tariff, a switch that is not active has changed none, and an
/// accepted offer has the number of the latest switch or the next one.
fn always(file: File) -> Result(Nil, String) {
  let falling =
    list.window_by_2(file.periods)
    |> list.all(fn(pair) {
      int.compare({ pair.0 }.from.count, { pair.1 }.from.count) == order.Gt
    })
  use <- bool.guard(!falling, Error("two tariffs in a month"))
  use _ <- result.try(case file.switch {
    Some(Switch(stage: Active(_), ..)) | None -> Ok(Nil)
    Some(Switch(number:, ..)) -> {
      let assert Ok(offer) = memory.accepted(file, number)
      let changed =
        list.any(file.periods, fn(p) { p.tariff == offer.terms.tariff })
      use <- bool.guard(changed, Error("a period without an active switch"))
      Ok(Nil)
    }
  })
  let latest = option.map(file.switch, fn(s) { s.number }) |> option.unwrap(0)
  let ahead = {
    use offer <- list.filter(dict.values(file.offers))
    case offer.standing {
      Accepted(number) -> number > latest
      _ -> False
    }
  }
  let open = case file.switch {
    Some(latest) -> switch.is_open(latest.stage)
    None -> False
  }
  case ahead, open {
    [], _ | [_], False -> Ok(Nil)
    _, _ -> Error("an offer was accepted beside an open switch")
  }
}

/// What must have happened as soon as nothing is due.
fn idle(file: File) -> Result(Nil, String) {
  let outdated = fn(offer: offer.Offer) {
    memory.corrected(file, offer.terms) != []
  }
  let saved =
    list.filter(dict.values(file.offers), fn(o) { o.standing == Saved })
  use <- bool.guard(
    list.any(saved, outdated),
    Error("a saved offer rests on a corrected month"),
  )
  let latest = option.map(file.switch, fn(s) { s.number }) |> option.unwrap(0)
  use <- bool.guard(
    result.is_ok(memory.accepted(file, latest + 1)),
    Error("an accepted offer started no switch"),
  )
  case file.switch {
    Some(Switch(number:, stage: Checking(..)))
    | Some(Switch(number:, stage: Review(_))) -> {
      let assert Ok(offer) = memory.accepted(file, number)
      use <- bool.guard(
        outdated(offer),
        Error("an open switch rests on a corrected month"),
      )
      Ok(Nil)
    }
    Some(Switch(number:, stage: Active(from))) -> {
      let assert Ok(offer) = memory.accepted(file, number)
      let period = contract.Period(from, offer.terms.tariff)
      use <- bool.guard(
        !list.contains(file.periods, period),
        Error("an active switch started no period"),
      )
      Ok(Nil)
    }
    _ -> Ok(Nil)
  }
}

/// No deadline is left. Two stages have none: the first waits for answers that
/// are owed to it, and the second for a person.
fn settled(file: File) -> Result(Nil, String) {
  let saved = list.any(dict.values(file.offers), fn(o) { o.standing == Saved })
  use <- bool.guard(saved, Error("a saved offer never ended"))
  case file.switch {
    None -> Ok(Nil)
    Some(Switch(stage: Checking(..), ..))
    | Some(Switch(stage: Unclear(_), ..)) -> Ok(Nil)
    Some(Switch(stage:, ..)) -> {
      use <- bool.guard(switch.is_open(stage), Error("a switch waits for ever"))
      Ok(Nil)
    }
  }
}
