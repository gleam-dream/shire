//// Whatever comes first, twice, late or never: the three contexts and the grid
//// operator in memory, under schedules that a seed chooses:
//// `gleam run -m explore_memory`. The rules are read after every turn, whenever
//// nothing is due, and at the end.

import billing
import billing/bill.{
  type Bill, Billed, Dispute, Disputed, Issued, Overdue, Paid, Pay, Waiting,
}
import billing/memory as books
import billing/price
import contracts.{SwitchOver, Undo}
import contracts/contract.{Begin, Period}
import contracts/ids.{Household, OfferId, TariffId}
import contracts/memory as sales
import contracts/month.{Month}
import contracts/offer.{Accept, Save, Saved, Terms, Used}
import contracts/switch.{
  type Stage, Active, Approve, AskingGrid, AwaitingMeter, Checking, Fixed,
  GridAnswered, Refused, Reject, Review, Reviewed, Scheduled, Switch, Switching,
  TakeBack, Unclear, Undoing, Withdraw, Withdrawn,
}
import contracts/tariff.{Open, Prices}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import metering
import metering/memory as meters
import metering/meter.{Booked, Exchanged, Install}
import metering/reading.{Confirm, Correct, Known, Missing, Record}
import shire/codec.{type Codec}
import shire/context
import shire/link
import shire/port.{type Memory}
import shire/runtime.{type Store}
import shire/schedule.{type Run}
import shire/simulation.{type Simulation}
import shire/workflow.{type Address, type Outlet}
import supplier/links

/// It begins with January 1970, when the clock of a memory store starts. The
/// offers rest on the two months before.
const nov = 23_638

const dec = 23_639

const jan = 23_640

const home = "h1"

const schedules = 800

type World {
  World(
    meters: meters.Meters,
    sales: sales.Books,
    books: books.Books,
    operator: Operator,
    /// What each switch has been, the last stage first.
    stages: Dict(Int, List(Stage)),
  )
}

pub fn main() -> Nil {
  let #(offered, accepted) = #(joined([]), joined(["1"]))
  let runs = {
    use seed <- list.map(
      list.index_map(list.repeat(Nil, schedules), fn(_, n) { n }),
    )
    let sim = case seed % 3 {
      0 -> offered
      _ -> accepted
    }
    // After a short schedule somebody has said nothing yet.
    case simulation.explore(sim, seed, 20 + seed % 70) {
      Ok(run) -> run
      Error(failure) -> panic as schedule.show(failure)
    }
  }
  let reached = {
    use #(name, holds) <- list.map(ends())
    #(name, list.count(runs, holds))
  }
  io.println(
    "explore: "
    <> int.to_string(schedules)
    <> " schedules of all three contexts kept the rules. Each end was reached in",
  )
  list.each(reached, fn(end) {
    io.println(
      "  " <> string.pad_start(int.to_string(end.1), 4, " ") <> " " <> end.0,
    )
  })
  // A rule about an end that never came would prove nothing.
  assert list.filter(reached, fn(end) { end.1 == 0 }) == []
}

/// The household has saved two offers, and accepted these.
fn joined(accepted: List(String)) -> Simulation(World) {
  let assert Ok(metering) = metering.new(meters.ports(), metering.waits())
  let assert Ok(contracts) = contracts.new(sales.ports(), contracts.waits())
  let assert Ok(billing) = billing.new(books.ports(), billing.to_pay())
  let operator = operator()
  let household = Household(home)

  // What happened before. All that it announced is still under way.
  let meters =
    runtime.memory(metering.definition, meters.no_meters())
    |> did("install", metering.meter, Install(home, False))
    |> did("nov", metering.reading, Record(home, nov, 200, 100))
    |> did("dec", metering.reading, Record(home, dec, 200, 100))
  let #(flat, night) = #(TariffId("flat"), TariffId("night"))
  let terms =
    Terms(night, 20_000, 17_600, [Used(Month(nov), 1), Used(Month(dec), 1)])
  let contracts_store =
    runtime.memory(contracts.definition, sales.empty())
    |> did("flat", contracts.tariff, Open(flat, Prices(30_000, 30_000, 1000)))
    |> did("night", contracts.tariff, Open(night, Prices(30_000, 18_000, 1000)))
    |> did("begin", contracts.contract, Begin(household, flat, Month(nov)))
    |> did("save 1", contracts.offer, Save(household, OfferId("1"), terms))
    |> did("save 2", contracts.offer, Save(household, OfferId("2"), terms))
    |> list.fold(accepted, _, fn(store, offer) {
      let accept = Accept(household, OfferId(offer))
      did(store, "accept " <> offer, contracts.offer, accept)
    })

  let reading = fn(id, command) {
    simulation.call(id, metering.reading, command)
  }
  let offer = fn(id, command) { simulation.call(id, contracts.offer, command) }
  let switch = fn(id, command) {
    simulation.call(id, contracts.switch, command)
  }
  let bill = fn(id, command) { simulation.call(id, billing.bill, command) }
  let grid = fn(id, command) { simulation.call(id, operator.orders, command) }
  let assert Ok(sim) =
    simulation.new(
      world: World(
        meters.no_meters(),
        sales.empty(),
        books.no_books(),
        idle_operator,
        dict.new(),
      ),
      contexts: [
        simulation.context(meters, fn(world, store) {
          World(..world, meters: runtime.data(store))
        }),
        simulation.context(contracts_store, fn(world, store) {
          let sales = runtime.data(store)
          World(..world, sales:, stages: seen(world.stages, sales))
        }),
        simulation.context(
          runtime.memory(billing.definition, books.no_books()),
          fn(world, store) { World(..world, books: runtime.data(store)) },
        ),
        simulation.context(
          runtime.memory(operator.definition, idle_operator),
          fn(world, store) { World(..world, operator: runtime.data(store)) },
        ),
      ],
      links: [
        simulation.outside(billing.letters),
        link.forward(from: contracts.grid, to: operator.orders, command: Take),
        link.forward(
          from: operator.answers,
          to: contracts.switch,
          command: said,
        ),
        ..list.map(links.all(metering, contracts, billing), fn(join) {
          join.link
        })
      ],
      calls: [
        offer("accept 1", Accept(household, OfferId("1"))),
        offer("accept 2", Accept(household, OfferId("2"))),
        switch("withdraw 1", Withdraw(household, 1)),
        switch("withdraw 2", Withdraw(household, 2)),
        switch("approve 1", Reviewed(household, 1, Approve)),
        switch("approve 2", Reviewed(household, 2, Approve)),
        switch("reject 1", Reviewed(household, 1, Reject)),
        simulation.call("exchanged", metering.meter, Exchanged(home)),
        reading("correct", Correct(home, dec, 180, 100)),
        reading("seen", Confirm(home, nov)),
        reading("much", Record(home, jan, 2000, 100)),
        bill("dispute", Dispute(home, nov)),
        bill("pay nov", Pay(home, nov, "r1", 10_000)),
        bill("pay dec", Pay(home, dec, "r2", 10_000)),
        grid("yes 1", Decide(True)),
        grid("yes 2", Decide(True)),
        grid("no 1", Decide(False)),
        grid("no 2", Decide(False)),
        grid("again 1", Repeat),
        grid("again 2", Repeat),
      ],
      always:,
      idle:,
      settled:,
    )
  sim
}

fn did(
  store: Store(Memory(db)),
  id: String,
  address: Address(c, a, r),
  command: c,
) -> Store(Memory(db)) {
  let assert Ok(#(store, runtime.Accepted(_))) =
    runtime.submit(store, id, address, command)
  store
}

fn seen(
  stages: Dict(Int, List(Stage)),
  sales: sales.Books,
) -> Dict(Int, List(Stage)) {
  case sales.file(sales, Household(home)).switch {
    None -> stages
    Some(Switch(number:, stage:)) -> {
      let before = dict.get(stages, number) |> result.unwrap([])
      use <- bool.guard(list.first(before) == Ok(stage), stages)
      dict.insert(stages, number, [stage, ..before])
    }
  }
}

// --- the grid operator ------------------------------------------------------

/// It answers when somebody there decides, perhaps before the order comes and
/// then at once, perhaps weeks later, and perhaps never. It may say it twice.
type Operator {
  Operator(
    /// Nobody has decided these, the first one first.
    open: List(contracts.GridOrder),
    /// What the next order will be told.
    next: Option(Bool),
    said: Option(Answer),
    /// The numbers of the switches that it has carried out and not undone.
    switched: List(Int),
  )
}

const idle_operator = Operator([], None, None, [])

type Answer {
  Answer(order: contracts.GridOrder, agreed: Bool)
}

type Heard {
  Take(contracts.GridOrder)
  Decide(agreed: Bool)
  Repeat
}

type Asked {
  Asked(
    definition: context.Definition(Memory(Operator)),
    orders: Address(Heard, Nil, Nil),
    answers: Outlet(Answer),
  )
}

fn operator() -> Asked {
  let ctx = context.rooted("operator", codec.unit) |> context.revision(1)
  let #(ctx, answers) = workflow.outlet(ctx, "answers", answer())
  let #(ctx, orders) =
    workflow.at(
      ctx,
      "orders",
      command: heard(),
      key: fn(_) { Nil },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let deciding =
    workflow.define(
      orders,
      port.memory(load: fn(operator, _) { #(operator, Nil) }, save: fn(_, s) {
        s.after
      }),
      decide: fn(operator: Operator, _, command, _) {
        case command, operator {
          Take(order), Operator(next: Some(agreed), ..) -> {
            let left = Operator(..operator, next: None)
            workflow.Accept(Nil, tell(left, Answer(order, agreed)))
          }
          Take(order), Operator(open:, ..) -> {
            let open = list.append(open, [order])
            workflow.Accept(Nil, #(Operator(..operator, open:), None))
          }
          Decide(agreed), Operator(open: [order, ..open], ..) -> {
            let left = Operator(..operator, open:)
            workflow.Accept(Nil, tell(left, Answer(order, agreed)))
          }
          Decide(agreed), Operator(open: [], ..) -> {
            let next = Some(agreed)
            workflow.Accept(Nil, #(Operator(..operator, next:), None))
          }
          Repeat, Operator(said: Some(answer), ..) ->
            workflow.Accept(Nil, #(operator, Some(answer)))
          Repeat, Operator(said: None, ..) -> workflow.Refuse(Nil)
        }
      },
      evolve: fn(_, change: #(Operator, Option(Answer))) { change.0 },
      react: fn(step, _) {
        case step.change.1 {
          Some(answer) -> [workflow.publish(answers, answer)]
          None -> []
        }
      },
    )
  let assert Ok(definition) = ctx |> context.workflow(deciding) |> context.build
  Asked(definition:, orders:, answers:)
}

fn tell(operator: Operator, answer: Answer) -> #(Operator, Option(Answer)) {
  let switched = case answer {
    Answer(SwitchOver(switch:, ..), True) -> [switch, ..operator.switched]
    Answer(Undo(switch:, ..), True) ->
      list.filter(operator.switched, fn(on) { on != switch })
    Answer(_, False) -> operator.switched
  }
  #(Operator(..operator, said: Some(answer), switched:), Some(answer))
}

fn said(answer: Answer) -> switch.Command {
  let words = case answer {
    Answer(SwitchOver(..), True) -> switch.GridAccepted
    Answer(SwitchOver(..), False) -> switch.GridRefused
    Answer(Undo(..), True) -> switch.GridUndone
    Answer(Undo(..), False) -> switch.GridTooLate
  }
  GridAnswered(answer.order.household, answer.order.switch, words)
}

fn order() -> Codec(contracts.GridOrder) {
  codec.pair(codec.boolean, codec.pair(codec.text, codec.integer))
  |> codec.map(
    format: "order",
    into: fn(order: contracts.GridOrder) {
      let whose = #(order.household.id, order.switch)
      case order {
        SwitchOver(..) -> #(False, whose)
        Undo(..) -> #(True, whose)
      }
    },
    from: fn(p) {
      let household = Household(p.1.0)
      case p.0 {
        False -> Ok(SwitchOver(household, p.1.1))
        True -> Ok(Undo(household, p.1.1))
      }
    },
  )
}

fn answer() -> Codec(Answer) {
  codec.pair(order(), codec.boolean)
  |> codec.map(
    format: "answer",
    into: fn(answer: Answer) { #(answer.order, answer.agreed) },
    from: fn(p) { Ok(Answer(p.0, p.1)) },
  )
}

fn heard() -> Codec(Heard) {
  let take = codec.variant("take", order(), Take)
  let decide = codec.variant("decide", codec.boolean, Decide)
  let repeat = codec.constant("repeat", Repeat)
  let cases = [
    codec.case_of(take),
    codec.case_of(decide),
    codec.case_of(repeat),
  ]
  use heard <- codec.variants(cases)
  case heard {
    Take(order) -> codec.tag(take, order)
    Decide(agreed) -> codec.tag(decide, agreed)
    Repeat -> codec.tag(repeat, Nil)
  }
}

// --- the rules --------------------------------------------------------------

/// After every turn. One tariff a month: the periods of contracts are in order,
/// and billing has none that contracts does not have. A switch that did not
/// become active has changed no period.
fn always(world: World) -> Result(Nil, String) {
  let periods = periods(world)
  let from = list.map(periods, fn(period) { period.0 })
  use <- broken(
    list.unique(from) != from
      || list.sort(from, fn(a, b) { int.compare(b, a) }) != from,
    "a month has two tariffs",
  )
  use <- broken(
    !list.all(billed_periods(world), list.contains(periods, _)),
    "billing has a tariff that contracts does not have",
  )
  let active = active(world)
  use <- broken(
    !list.all(list.take(from, list.length(from) - 1), fn(month) {
      list.any(active, fn(switch) { switch.1 == month })
    }),
    "a period began without an active switch",
  )
  use <- broken(
    list.any(dict.values(world.stages), fn(stages) {
      taken_back(stages)
      && list.any(stages, fn(stage) {
        case stage {
          Scheduled(_) -> True
          _ -> False
        }
      })
    }),
    "a withdrawal was forgotten when the grid operator accepted",
  )
  use #(key, bill) <- list.try_each(dict.to_list(world.books.bills))
  // Until the bill has heard of a new tariff, it has the price of an older one.
  let costs = {
    use #(#(_, from), tariff) <- list.filter_map(dict.to_list(
      world.books.periods,
    ))
    case from <= key.1 {
      True -> Ok(price.price(bill.used, tariff))
      False -> Error(Nil)
    }
  }
  use <- broken(
    bill.lines(bill) != [] && !list.contains(costs, bill.total(bill)),
    "the lines of a bill do not add up",
  )
  Ok(Nil)
}

/// When nothing is due, everybody has heard everything, and whoever waits has a
/// reason to.
fn idle(world: World) -> Result(Nil, String) {
  use <- broken(
    list.sort(billed_periods(world), fn(a, b) { int.compare(b.0, a.0) })
      != periods(world),
    "billing does not have the tariffs of contracts",
  )
  use <- broken(
    list.length(periods(world)) != 1 + list.length(active(world)),
    "an active switch began no period",
  )
  let file = sales.file(world.sales, Household(home))
  use _ <- result.try({
    use #(key, month) <- list.try_each(dict.to_list(world.meters.months))
    case month {
      Missing -> Ok(Nil)
      Known(reading, verifying) -> {
        use <- broken(
          dict.get(file.versions, Month(key.1)) != Ok(reading.version),
          "contracts does not have the newest version",
        )
        let used =
          price.Use(reading.day_kwh, reading.night_kwh, reading.version)
        case dict.get(world.books.bills, key) {
          Error(Nil) | Ok(Waiting(_)) -> Error("a known month is not billed")
          Ok(Billed(stage:, ..) as bill) -> {
            let assert Some(tariff) = books.tariff(world.books, home, key.1)
            use <- broken(
              bill.used != used,
              "a bill does not have the newest use",
            )
            use <- broken(
              bill.total(bill) != price.price(used, tariff),
              "a bill does not have the price of its month",
            )
            use <- broken(
              { stage == Disputed } != verifying,
              "a dispute waits for nobody, or a visitor looks for nothing",
            )
            Ok(Nil)
          }
        }
      }
    }
  })
  case file.switch {
    Some(Switch(_, Checking(AwaitingMeter(_), _))) ->
      case dict.get(world.meters.meters, home) {
        Ok(Booked(..)) -> Ok(Nil)
        _ -> Error("a switch waits for a meter that nobody exchanges")
      }
    Some(Switch(_, Checking(..))) -> Error("a switch waits for the debt")
    Some(Switch(number, AskingGrid(question)))
    | Some(Switch(number, Unclear(question))) -> {
      let order = case question {
        Switching(_) -> SwitchOver(Household(home), number)
        Undoing(_) -> Undo(Household(home), number)
      }
      use <- broken(
        !list.contains(world.operator.open, order),
        "a switch waits for an answer that the grid operator has given",
      )
      Ok(Nil)
    }
    _ -> Ok(Nil)
  }
}

/// At the end nobody waits, except for the grid operator, and it has switched
/// over exactly those who have the new tariff or are still to be undone.
fn settled(world: World) -> Result(Nil, String) {
  use _ <- result.try(idle(world))
  let file = sales.file(world.sales, Household(home))
  use _ <- result.try(case file.switch {
    Some(Switch(_, Checking(..)))
    | Some(Switch(_, Review(_)))
    | Some(Switch(_, AskingGrid(_)))
    | Some(Switch(_, Scheduled(_)))
    | Some(Switch(_, Fixed(_))) -> Error("a switch is forgotten")
    _ -> Ok(Nil)
  })
  use <- broken(
    list.any(dict.values(file.offers), fn(offer) { offer.standing == Saved }),
    "an offer is forgotten",
  )
  use _ <- result.try({
    use bill <- list.try_each(dict.values(world.books.bills))
    case bill {
      Billed(stage: Issued(_), ..) | Billed(stage: Disputed, ..) | Waiting(_) ->
        Error("a bill is forgotten")
      Billed(stage: Overdue(_), ..) | Billed(stage: Paid, ..) -> Ok(Nil)
    }
  })
  let undoing =
    list.filter_map(world.operator.open, fn(order) {
      case order {
        Undo(switch:, ..) -> Ok(switch)
        SwitchOver(..) -> Error(Nil)
      }
    })
  let ours =
    list.append(undoing, list.map(active(world), fn(switch) { switch.0 }))
  use <- broken(
    list.sort(world.operator.switched, int.compare)
      != list.sort(ours, int.compare),
    "the grid operator and contracts do not agree",
  )
  Ok(Nil)
}

fn broken(
  is: Bool,
  words: String,
  otherwise: fn() -> Result(Nil, String),
) -> Result(Nil, String) {
  bool.lazy_guard(is, fn() { Error(words) }, otherwise)
}

/// The household withdrew, or was late with a bill, while the grid operator had
/// the order.
fn taken_back(stages: List(Stage)) -> Bool {
  list.contains(stages, AskingGrid(Switching(TakeBack)))
  || list.contains(stages, Unclear(Switching(TakeBack)))
}

/// The tariffs of contracts with their first months, the newest first.
fn periods(world: World) -> List(#(Int, String)) {
  use Period(from:, tariff:) <- list.map(
    sales.file(world.sales, Household(home)).periods,
  )
  #(from.count, tariff.id)
}

fn billed_periods(world: World) -> List(#(Int, String)) {
  use #(#(_, from), tariff) <- list.map(dict.to_list(world.books.periods))
  #(from, tariff.name)
}

/// The switches that came to the new tariff, with its first month.
fn active(world: World) -> List(#(Int, Int)) {
  use #(number, stages) <- list.filter_map(dict.to_list(world.stages))
  case stages {
    [Active(from), ..] -> Ok(#(number, from.count))
    _ -> Error(Nil)
  }
}

// --- the ends ---------------------------------------------------------------

/// What must have come of a switch, an offer, a bill or the meter in some
/// schedule.
fn ends() -> List(#(String, fn(Run(World)) -> Bool)) {
  let switch = fn(name, holds: fn(List(Stage)) -> Bool) {
    use world: World <- end("switch " <> name)
    list.any(dict.values(world.stages), holds)
  }
  let refused = fn(name, holds) {
    use stages <- switch("refused: " <> name)
    case stages {
      [Refused(reason), ..] -> holds(reason)
      _ -> False
    }
  }
  let offer = fn(name, standing) {
    use world: World <- end("offer " <> name)
    let offers = sales.file(world.sales, Household(home)).offers
    list.any(dict.values(offers), fn(offer) { offer.standing == standing })
  }
  let bill = fn(name, holds: fn(Bill) -> Bool) {
    use world: World <- end("bill " <> name)
    list.any(dict.values(world.books.bills), holds)
  }
  let meter = fn(name, meter) {
    use world: World <- end("meter " <> name)
    dict.get(world.meters.meters, home) == Ok(meter)
  }
  [
    switch("active", fn(stages) {
      case stages {
        [Active(_), Scheduled(_), ..] -> True
        _ -> False
      }
    }),
    switch("active, too late to undo it", fn(stages) {
      case stages {
        [Active(_), Fixed(_), ..] -> True
        _ -> False
      }
    }),
    switch(
      "active, the first of the month was past when it was too late",
      fn(stages) {
        case stages {
          [Active(_), AskingGrid(_), ..] | [Active(_), Unclear(_), ..] -> True
          _ -> False
        }
      },
    ),
    switch("active, after more than ten days of the grid operator", fn(stages) {
      case stages {
        [Active(_), _, Unclear(_), ..] -> True
        _ -> False
      }
    }),
    refused("large debt", fn(reason) {
      case reason {
        switch.LargeDebt(_) -> True
        _ -> False
      }
    }),
    refused("no meter for the night", fn(r) { r == switch.NoNightMeter }),
    refused("by a person", fn(reason) { reason == switch.Rejected }),
    refused("nobody looked", fn(reason) { reason == switch.NotReviewed }),
    refused("by the grid operator", fn(reason) { reason == switch.ByGrid }),
    switch("withdrawn before the grid operator was asked", fn(stages) {
      case stages {
        [Withdrawn, Checking(..), ..] | [Withdrawn, Review(_), ..] -> True
        _ -> False
      }
    }),
    switch("withdrawn and undone", fn(stages) {
      case stages {
        [Withdrawn, AskingGrid(_), ..] | [Withdrawn, Unclear(_), ..] -> True
        _ -> False
      }
    }),
    switch("withdrawn while the grid operator was asked", fn(stages) {
      list.first(stages) == Ok(Withdrawn) && taken_back(stages)
    }),
    switch("outdated by a correction", fn(stages) {
      list.first(stages) == Ok(switch.Outdated)
    }),
    switch("unclear, the grid operator never answered", fn(stages) {
      case stages {
        [Unclear(_), ..] -> True
        _ -> False
      }
    }),
    offer("accepted", offer.Accepted(1)),
    offer("expired", offer.Expired),
    offer("outdated", offer.Outdated),
    bill("paid", fn(bill) {
      case bill {
        Billed(stage: Paid, ..) -> True
        _ -> False
      }
    }),
    bill("overdue", fn(bill) {
      case bill {
        Billed(stage: Overdue(_), ..) -> True
        _ -> False
      }
    }),
    meter("exchanged", meter.Ready),
    meter("not exchanged", meter.Unable),
    turn("bill in doubt, and somebody looked", "Confirm", "accepted Confirmed"),
    turn("bill in doubt, and nobody looked", "GiveUp", "accepted CannotTell"),
    turn("grid operator said it twice", "Repeat", "accepted Nil"),
  ]
}

fn end(name: String, holds: fn(World) -> Bool) {
  #(name, fn(run: Run(World)) { holds(run.world) })
}

fn turn(name: String, command: String, outcome: String) {
  #(name, fn(run: Run(World)) {
    use frame <- list.any(run.trace)
    use commit <- list.any(frame.commits)
    !commit.again
    && string.starts_with(commit.command, command)
    && commit.outcome == outcome
  })
}
