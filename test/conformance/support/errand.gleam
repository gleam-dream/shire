//// Test support: two workflows, one asking the other. An errand, one
//// partition per errand, starts and waits for its work until a deadline:
//// done in time, it rests done; past its deadline, it rests lapsed; done
//// after it lapsed, it corrects its record to done late. A trip, one
//// partition per trip, asks an errand to start and waits a day for its
//// answer: it rests with what the errand answered, or gives up.
////
//// Neither names what it owes: an errand that starts waits, so whoever
//// asked it is owed its answer until it rests.

import canton
import canton/contract.{type Inbox}
import canton/storage.{type Storage}
import canton/workflow.{type Next, type Run, Rest, Stay, Wait, Workflow}
import conformance/support/codecs
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

// The errand.

pub type Errand {
  Idle
  Working
  Done
  Lapsed
  DoneLate
}

pub type ErrandCommand {
  /// Start, with `minutes` to do it in.
  Begin(errand: String, minutes: Int)
  Finish(errand: String)
}

pub type ErrandSignal {
  Due
}

pub type ErrandRefusal {
  AlreadyBegun
  NotBegun
}

pub fn errands() -> Inbox(ErrandCommand, Errand, ErrandRefusal) {
  contract.inbox(
    of: contract.name("errand"),
    commands: codecs.term(),
    key: fn(command: ErrandCommand) { contract.partition(command.errand) },
  )
  |> contract.answering(codecs.term())
  |> contract.refusing(codecs.term())
}

pub fn errand_flow() -> workflow.Workflow(
  Errand,
  ErrandCommand,
  ErrandSignal,
  ErrandRefusal,
) {
  Workflow(
    initial: Idle,
    decide: fn(state, at, command) {
      case state, command {
        Idle, Begin(minutes:, ..) ->
          Ok(
            Wait(
              Working,
              until: workflow.deadline(
                at: timestamp.add(at, duration.minutes(minutes)),
                fires: Due,
              ),
              effects: [],
            ),
          )
        _, Begin(..) -> Error(AlreadyBegun)
        Working, Finish(_) -> Ok(Rest(Done, []))
        Lapsed, Finish(_) -> Ok(Rest(DoneLate, []))
        Done, Finish(_) | DoneLate, Finish(_) -> Ok(Stay([]))
        Idle, Finish(_) -> Error(NotBegun)
      }
    },
    react: fn(state, _at, signal) {
      case state, signal {
        Working, Due -> Ok(Rest(Lapsed, []))
        _, Due -> Ok(Stay([]))
      }
    },
  )
}

pub fn errand_initial() -> Run(Errand, ErrandSignal) {
  workflow.initial_run(errand_flow())
}

/// An errand's answer: where it stands.
pub fn errand(
  storage: Storage(
    Run(Errand, ErrandSignal),
    ErrandCommand,
    workflow.Moved(Errand, ErrandSignal),
  ),
) -> canton.Defined(
  Run(Errand, ErrandSignal),
  _,
  ErrandCommand,
  ErrandSignal,
  Errand,
  ErrandRefusal,
) {
  canton.from_decider(
    decider: workflow.decider(errand_flow()),
    storage:,
    accepts: errands(),
    signals: codecs.term(),
    answer: fn(_command, run: Run(Errand, ErrandSignal), _changes) { run.state },
    hears: [],
  )
}

// The trip.

pub type Trip {
  Home
  Away
  Back(errand: Errand)
  GaveUp
}

pub type TripCommand {
  Go(trip: String, errand: String, minutes: Int)
}

pub type TripSignal {
  Heard(came: contract.Reply(Errand, ErrandRefusal))
  GiveUp
}

pub type TripRefusal {
  Gone
}

pub fn trips() -> Inbox(TripCommand, Trip, TripRefusal) {
  contract.inbox(
    of: contract.name("trip"),
    commands: codecs.term(),
    key: fn(command: TripCommand) { contract.partition(command.trip) },
  )
  |> contract.answering(codecs.term())
  |> contract.refusing(codecs.term())
}

pub fn trip_flow() -> workflow.Workflow(
  Trip,
  TripCommand,
  TripSignal,
  TripRefusal,
) {
  Workflow(initial: Home, decide: trip_decide, react: trip_react)
}

fn trip_decide(
  state: Trip,
  at: Timestamp,
  command: TripCommand,
) -> Result(Next(Trip, TripSignal), TripRefusal) {
  case state, command {
    Home, Go(errand:, minutes:, ..) ->
      Ok(
        Wait(
          Away,
          until: workflow.deadline(
            at: timestamp.add(at, duration.hours(24)),
            fires: GiveUp,
          ),
          effects: [canton.ask(errands(), Begin(errand, minutes))],
        ),
      )
    _, Go(..) -> Error(Gone)
  }
}

fn trip_react(
  state: Trip,
  _at: Timestamp,
  signal: TripSignal,
) -> Result(Next(Trip, TripSignal), String) {
  case state, signal {
    Away, Heard(contract.Answered(errand)) -> Ok(Rest(Back(errand), []))
    Away, Heard(_) | Away, GiveUp -> Ok(Rest(GaveUp, []))
    _, _ -> Ok(Stay([]))
  }
}

pub fn trip_initial() -> Run(Trip, TripSignal) {
  workflow.initial_run(trip_flow())
}

/// A trip's answer: where it stands.
pub fn trip(
  storage: Storage(
    Run(Trip, TripSignal),
    TripCommand,
    workflow.Moved(Trip, TripSignal),
  ),
) -> canton.Defined(
  Run(Trip, TripSignal),
  _,
  TripCommand,
  TripSignal,
  Trip,
  TripRefusal,
) {
  canton.from_decider(
    decider: workflow.decider(trip_flow()),
    storage:,
    accepts: trips(),
    signals: codecs.term(),
    answer: fn(_command, run: Run(Trip, TripSignal), _changes) { run.state },
    hears: [
      canton.on_answer(errands(), fn(_asked, came) { Heard(came) }),
    ],
  )
}
