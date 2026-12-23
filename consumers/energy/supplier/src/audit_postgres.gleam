//// One switch, from the simulation to the first bill's tariff, read back from
//// what the three contexts recorded: `gleam run -m audit_postgres`. Every turn is
//// found by an ID that is known, and every recorded decision of contracts is made
//// again by today's rules.

import contracts.{SwitchOver, Undo}
import contracts/contract.{Begin}
import contracts/formats
import contracts/ids.{Household, OfferId, TariffId}
import contracts/month.{Month}
import contracts/offer.{Accept, Save, Terms}
import contracts/switch.{
  Active, AskingGrid, AwaitingBoth, AwaitingMeter, Checking, Clear, DebtAnswered,
  GoOn, GridAccepted, GridAnswered, GridUndone, MeterAnswered, Ready, Scheduled,
  Start, Switching, TimeUp,
}
import contracts/tariff.{Open, Prices}
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/timestamp
import metering/meter.{Exchanged, Install}
import metering/reading.{Record}
import shire/codec
import shire/port.{type Postgres}
import shire/runtime.{
  type Audit, type Replay, type Store, Accepted, Diverged, Owed, Refused,
}
import shire/telemetry
import supplier
import supplier/grid.{Now}
import supplier/simulate.{simulate}
import trial.{accepted, eventually}

type Stores =
  List(#(String, Store(Postgres)))

type Turn {
  Turn(context: String, audit: Audit, replay: Replay)
}

pub fn main() -> Nil {
  let pool = trial.pool()
  let waits = supplier.waits()
  let first_day = fn(_) { timestamp.unix_epoch }
  let assert Ok(app) =
    supplier.open(
      pool,
      supplier.Waits(
        ..waits,
        contracts: contracts.Waits(..waits.contracts, first_day:),
      ),
      post: fn(_, _) { Ok(Nil) },
      order: fn(_, order) {
        case order {
          SwitchOver(..) -> Ok(Now(GridAccepted))
          Undo(..) -> Ok(Now(GridUndone))
        }
      },
    )
  // Shire's events name each item that a worker delivered, as a log would.
  let events = process.new_subject()
  let observer = process.new_name("observer")
  let assert Ok(_) =
    telemetry.observer(observer, process.send(events, _)).start()
  let supplier.Stores(metering:, contracts:, billing:) = app.stores
  let stores = [
    #("contracts", runtime.observed(contracts, observer)),
    #("metering", runtime.observed(metering, observer)),
    #("billing", runtime.observed(billing, observer)),
  ]
  let household = Household("h1")
  let next = month.after(timestamp.system_time())
  let last = Month(next.count - 2)
  let #(flat, night) = #(TariffId("flat"), TariffId("night"))
  let open = Open(flat, Prices(30_000, 30_000, 1000))
  accepted(contracts, "flat", app.contracts.tariff, open)
  let open = Open(night, Prices(30_000, 18_000, 1000))
  accepted(contracts, "night", app.contracts.tariff, open)
  accepted(metering, "meter", app.metering.meter, Install("h1", False))
  let begin = Begin(household, flat, last)
  accepted(contracts, "begin", app.contracts.contract, begin)
  let record = Record("h1", last.count, 200, 100)
  accepted(metering, "read", app.metering.reading, record)
  let turns = fn(context, workflow, count) {
    use <- eventually(context <> " " <> workflow)
    trial.turns(pool, context, workflow) == count
  }
  trial.working(trial.stores(app), fn() {
    turns("contracts", "use", 1)
    turns("billing", "letters", 1)
  })

  let assert Ok(Terms(present: 10_000, offered: 8800, ..) as terms) =
    simulate(
      metering:,
      contracts:,
      household:,
      tariff: night,
      before: Month(next.count - 1),
    )
  let offer = OfferId("1")
  let save = Save(household, offer, terms)
  accepted(contracts, "save", app.contracts.offer, save)
  accepted(contracts, "accept", app.contracts.offer, Accept(household, offer))
  trial.working(list.map(stores, fn(store) { store.1 }), fn() {
    // The debt is answered, and the meter has to be exchanged first.
    turns("contracts", "switch", 2)
    turns("metering", "meter", 2)
    accepted(metering, "exchange", app.metering.meter, Exchanged("h1"))
    turns("billing", "account", 2)
  })

  let submitted = [
    #("contracts", "save"),
    #("contracts", "accept"),
    #("metering", "exchange"),
  ]
  let delivered = delivered(events)
  let read = fn(stores) {
    list.append(
      list.flat_map(submitted, submission(stores, _)),
      list.flat_map(delivered, delivery(stores, _)),
    )
    |> list.sort(fn(a, b) { timestamp.compare(a.audit.time, b.audit.time) })
  }
  let trail = read(stores)
  // Metering, billing and the contract itself keep no evidence for a replay.
  assert list.sort(list.map(trail, brief), string.compare)
    == [
      "billing: account accepted InsufficientEvidence",
      "billing: debt accepted InsufficientEvidence",
      "contracts: contract accepted InsufficientEvidence",
      "contracts: debt accepted Reproduced",
      "contracts: grid accepted Reproduced",
      "contracts: meter accepted Reproduced",
      "contracts: offer accepted Reproduced",
      "contracts: offer accepted Reproduced",
      "contracts: switch accepted Reproduced",
      "contracts: switch accepted Reproduced",
      "contracts: switch accepted Reproduced",
      "contracts: switch accepted Reproduced",
      "contracts: switch accepted Reproduced",
      "contracts: tariff_started accepted Reproduced",
      "contracts: tariff_started/billing accepted Reproduced",
      "metering: meter accepted InsufficientEvidence",
      "metering: meter owed InsufficientEvidence",
    ]
  let story = list.filter_map(trail, switched)
  let assert [
    #(Start(number: 1, ..), Checking(AwaitingBoth, None)),
    #(DebtAnswered(debt: Clear, ..), Checking(AwaitingMeter(None), None)),
    #(MeterAnswered(meter: Ready, ..), AskingGrid(Switching(GoOn))),
    #(GridAnswered(answer: GridAccepted, ..), Scheduled(from)),
    #(TimeUp(..), Active(since)),
  ] = story
  assert #(from, since) == #(next, next)
  list.each(story, fn(turn) {
    io.println(
      "audit: " <> string.inspect(turn.0) <> " -> " <> string.inspect(turn.1),
    )
  })

  // With other rules the record says which decision would be another one. Here
  // the calendar decides when the switch becomes active.
  let other = trial.open(pool).stores
  let trail =
    read([
      #("contracts", other.contracts),
      #("metering", other.metering),
      #("billing", other.billing),
    ])
  let diverged = list.filter(trail, fn(turn) { turn.replay == Diverged })
  let assert [#(GridAnswered(..), Scheduled(_))] =
    list.filter_map(diverged, switched)
  io.println(
    "audit: 17 turns in three contexts, and the decisions of contracts come out the same; with another first of the month one does not",
  )
}

/// The context and the ID of each item, until there are no more.
fn delivered(events: Subject(telemetry.Event)) -> List(#(String, String)) {
  case process.receive(events, 200) {
    Error(Nil) -> []
    Ok(telemetry.Called(
      context:,
      call: telemetry.Deliver(work:, ..),
      ending: telemetry.Accepted,
      ..,
    )) -> [#(context, work), ..delivered(events)]
    Ok(_) -> delivered(events)
  }
}

fn submission(stores: Stores, of: #(String, String)) -> List(Turn) {
  let #(context, id) = of
  let assert Ok(store) = list.key_find(stores, context)
  case runtime.audit(store, id), runtime.replay(store, id) {
    Ok(Some(audit)), Ok(replay) -> [Turn(context, audit, replay)]
    Ok(None), Ok(runtime.NotRecorded) -> []
    audit, replay -> panic as string.inspect(#(audit, replay))
  }
}

/// A message to another context has up to three turns: the delivery here, the
/// receiver's under an ID made from this one, and the one that took the answer.
fn delivery(stores: Stores, of: #(String, String)) -> List(Turn) {
  let #(context, id) = of
  let assert Ok(store) = list.key_find(stores, context)
  let assert Ok(Some(audit)) = runtime.audit_delivery(store, id)
  let assert Ok(replay) = runtime.replay_delivery(store, id)
  let sent = "shire:" <> context <> ":" <> id
  list.flatten([
    [Turn(context, audit, replay)],
    list.flat_map(stores, fn(to) { submission(stores, #(to.0, sent)) }),
    submission(stores, #(context, sent <> ":reply")),
  ])
}

fn brief(turn: Turn) -> String {
  let outcome = case turn.audit.recorded.outcome {
    Accepted(_) -> "accepted"
    Refused(_) -> "refused"
    Owed -> "owed"
  }
  let what = turn.audit.recorded.workflow <> " " <> outcome
  turn.context <> ": " <> what <> " " <> string.inspect(turn.replay)
}

/// A turn of the switch in contracts' own words.
fn switched(turn: Turn) -> Result(#(switch.Command, switch.Stage), Nil) {
  case turn.audit.recorded {
    runtime.Recorded("switch", Accepted(answer)) -> {
      let commands = codec.initial("switch", formats.switch_command())
      let answers = codec.initial("switch answer", formats.stage())
      let assert Ok(command) = codec.decode(commands, turn.audit.command)
      let assert Ok(stage) = codec.decode(answers, answer)
      Ok(#(command, stage))
    }
    _ -> Error(Nil)
  }
}
