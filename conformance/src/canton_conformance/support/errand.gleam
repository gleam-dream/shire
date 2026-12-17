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
import canton/workflow.{
  type Answering, type Next, type Run, AnswerAtRest, Keep, Rest, Wait,
}
import canton_conformance/support/codecs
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

/// What an errand arms: its deadline.
pub type ErrandTimer {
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

fn errand_decide(
  state: Errand,
  at: Timestamp,
  command: ErrandCommand,
) -> Result(Answering(Errand, ErrandTimer), ErrandRefusal) {
  case state, command {
    Idle, Begin(minutes:, ..) ->
      Ok(
        AnswerAtRest(
          Wait(
            Working,
            until: workflow.deadline(
              at: timestamp.add(at, duration.minutes(minutes)),
              fires: Due,
            ),
            effects: [],
          ),
        ),
      )
    _, Begin(..) -> Error(AlreadyBegun)
    Working, Finish(_) -> Ok(AnswerAtRest(Rest(Done, [])))
    Lapsed, Finish(_) -> Ok(AnswerAtRest(Rest(DoneLate, [])))
    Done, Finish(_) | DoneLate, Finish(_) -> Ok(AnswerAtRest(Keep(state, [])))
    Idle, Finish(_) -> Error(NotBegun)
  }
}

fn errand_fire(
  state: Errand,
  _at: Timestamp,
  timer: ErrandTimer,
) -> Result(Next(Errand, ErrandTimer), String) {
  case state, timer {
    Working, Due -> Ok(Rest(Lapsed, []))
    _, Due -> Ok(Keep(state, []))
  }
}

pub fn errand_initial() -> fn(contract.Partition) -> Run(Errand, ErrandTimer) {
  workflow.resting(fn(_) { Idle })
}

/// An errand's answer: where it stands.
pub fn errand(
  storage: Storage(
    Run(Errand, ErrandTimer),
    ErrandCommand,
    workflow.Moved(Errand, ErrandTimer),
  ),
) -> workflow.Defined(Errand, ErrandCommand, ErrandTimer, Errand, ErrandRefusal) {
  canton.context(
    named: contract.name("errand"),
    storage:,
    evolve: workflow.evolve,
  )
  |> canton.accepts_answering(
    errands(),
    decide: workflow.deciding(errand_decide),
    answer: fn(_command, run: Run(Errand, ErrandTimer), _changes) { run.state },
  )
  |> canton.timers(codec: codecs.term(), fire: workflow.reacting(errand_fire))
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

/// What a trip hears: the errand's answer.
pub type TripHeard {
  Heard(came: contract.Reply(Errand, ErrandRefusal))
}

/// What a trip arms: its deadline.
pub type TripTimer {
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

fn trip_decide(
  state: Trip,
  at: Timestamp,
  command: TripCommand,
) -> Result(Answering(Trip, TripTimer), TripRefusal) {
  case state, command {
    Home, Go(errand:, minutes:, ..) ->
      Ok(
        AnswerAtRest(
          Wait(
            Away,
            until: workflow.deadline(
              at: timestamp.add(at, duration.hours(24)),
              fires: GiveUp,
            ),
            effects: [canton.ask(errands(), Begin(errand, minutes))],
          ),
        ),
      )
    _, Go(..) -> Error(Gone)
  }
}

fn trip_react(
  state: Trip,
  _at: Timestamp,
  heard: TripHeard,
) -> Result(Next(Trip, TripTimer), String) {
  case state, heard {
    Away, Heard(contract.Answered(errand)) -> Ok(Rest(Back(errand), []))
    Away, Heard(_) -> Ok(Rest(GaveUp, []))
    _, _ -> Ok(Keep(state, []))
  }
}

fn trip_fire(
  state: Trip,
  _at: Timestamp,
  timer: TripTimer,
) -> Result(Next(Trip, TripTimer), String) {
  case state, timer {
    Away, GiveUp -> Ok(Rest(GaveUp, []))
    _, _ -> Ok(Keep(state, []))
  }
}

pub fn trip_initial() -> fn(contract.Partition) -> Run(Trip, TripTimer) {
  workflow.resting(fn(_) { Home })
}

/// A trip's answer: where it stands.
pub fn trip(
  storage: Storage(
    Run(Trip, TripTimer),
    TripCommand,
    workflow.Moved(Trip, TripTimer),
  ),
) -> workflow.Defined(Trip, TripCommand, TripTimer, Trip, TripRefusal) {
  canton.context(
    named: contract.name("trip"),
    storage:,
    evolve: workflow.evolve,
  )
  |> canton.accepts_answering(
    trips(),
    decide: workflow.deciding(trip_decide),
    answer: fn(_command, run: Run(Trip, TripTimer), _changes) { run.state },
  )
  |> canton.hears(
    [canton.on_answer(errands(), fn(_asked, came) { Heard(came) })],
    react: workflow.reacting(trip_react),
  )
  |> canton.timers(codec: codecs.term(), fire: workflow.reacting(trip_fire))
}
