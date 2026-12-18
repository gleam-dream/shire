//// Test support: three workflows, two asking the first. An errand, one
//// partition per errand, starts and waits for its work until a deadline:
//// done in time, it rests done; past its deadline, it rests lapsed; done
//// after it lapsed, it corrects its record to done late. A trip, one
//// partition per trip, asks an errand to start and waits a day for its
//// answer: it rests with what the errand answered, or gives up. A tour,
//// one partition per tour, asks several errands in one move and waits a
//// day: it rests joined when the last of them answers.
////
//// None names what it owes: an errand that starts waits, so whoever
//// asked it is owed its answer until it rests.

import gleam/list
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire
import shire/contract.{type Inbox}
import shire/storage.{type Storage}
import shire/workflow.{type Answering, type Next, AnswerAtRest, Keep, Rest, Wait}
import shire_conformance/support/codecs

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

pub fn errand_initial() -> fn(contract.Partition) -> Errand {
  fn(_) { Idle }
}

/// An errand's answer: where it stands.
pub fn errand(
  storage: Storage(Errand, ErrandCommand, Errand),
) -> workflow.Defined(Errand, ErrandCommand, ErrandTimer, Errand, ErrandRefusal) {
  shire.state_machine(
    named: contract.name("errand"),
    storage:,
    evolve: workflow.evolve,
  )
  |> shire.accepts_answering(
    errands(),
    decide: workflow.deciding(errand_decide),
    answer: fn(_command, state: Errand, _changes) { state },
  )
  |> shire.timers(codec: codecs.term(), fire: workflow.reacting(errand_fire))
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
            effects: [shire.ask(errands(), Begin(errand, minutes))],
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

pub fn trip_initial() -> fn(contract.Partition) -> Trip {
  fn(_) { Home }
}

/// A trip's answer: where it stands.
pub fn trip(
  storage: Storage(Trip, TripCommand, Trip),
) -> workflow.Defined(Trip, TripCommand, TripTimer, Trip, TripRefusal) {
  shire.state_machine(
    named: contract.name("trip"),
    storage:,
    evolve: workflow.evolve,
  )
  |> shire.accepts_answering(
    trips(),
    decide: workflow.deciding(trip_decide),
    answer: fn(_command, state: Trip, _changes) { state },
  )
  |> shire.hears(
    [shire.on_answer(errands(), fn(_asked, came) { Heard(came) })],
    react: workflow.reacting(trip_react),
  )
  |> shire.timers(codec: codecs.term(), fire: workflow.reacting(trip_fire))
}

// The tour.

/// A tour: its errands asked in one move, each still out or come back.
pub type Tour {
  Planned
  /// Out on `out`, with what came back of the others, in the order heard.
  Out(out: List(String), back: List(#(String, Errand)))
  /// Every errand came back.
  Joined(back: List(#(String, Errand)))
  Abandoned
}

pub type TourCommand {
  /// Ask each of `errands` to start, with `minutes` to do it in.
  Gather(tour: String, errands: List(String), minutes: Int)
}

/// What a tour hears: one errand's answer.
pub type TourHeard {
  Returned(errand: String, came: contract.Reply(Errand, ErrandRefusal))
}

/// What a tour arms: its deadline.
pub type TourTimer {
  Abandon
}

pub fn tours() -> Inbox(TourCommand, Tour, Nil) {
  contract.inbox(
    of: contract.name("tour"),
    commands: codecs.term(),
    key: fn(command: TourCommand) { contract.partition(command.tour) },
  )
  |> contract.answering(codecs.term())
}

fn tour_decide(
  state: Tour,
  at: Timestamp,
  command: TourCommand,
) -> Result(Answering(Tour, TourTimer), Nil) {
  let errand_inbox = errands()
  case state, command {
    Planned, Gather(errands:, minutes:, ..) ->
      Ok(
        AnswerAtRest(Wait(
          Out(out: errands, back: []),
          until: workflow.deadline(
            at: timestamp.add(at, duration.hours(24)),
            fires: Abandon,
          ),
          // The fan-out: one ask per errand, all in this one move.
          effects: list.map(errands, fn(errand) {
            shire.ask(errand_inbox, Begin(errand, minutes))
          }),
        )),
      )
    _, Gather(..) -> Ok(AnswerAtRest(Keep(state, [])))
  }
}

fn tour_react(
  state: Tour,
  _at: Timestamp,
  heard: TourHeard,
) -> Result(Next(Tour, TourTimer), String) {
  case state, heard {
    Out(out:, back:), Returned(errand:, came: contract.Answered(errand_state))
    ->
      case list.contains(out, errand) {
        False -> Ok(Keep(state, []))
        True -> {
          let out = list.filter(out, fn(one) { one != errand })
          let back = list.append(back, [#(errand, errand_state)])
          // The join: the last answer rests the run; any other keeps it
          // waiting on its deadline.
          case out {
            [] -> Ok(Rest(Joined(back), []))
            _ -> Ok(Keep(Out(out:, back:), []))
          }
        }
      }
    Out(..), Returned(..) -> Ok(Rest(Abandoned, []))
    _, _ -> Ok(Keep(state, []))
  }
}

fn tour_fire(
  state: Tour,
  _at: Timestamp,
  timer: TourTimer,
) -> Result(Next(Tour, TourTimer), String) {
  case state, timer {
    Out(..), Abandon -> Ok(Rest(Abandoned, []))
    _, _ -> Ok(Keep(state, []))
  }
}

pub fn tour_initial() -> fn(contract.Partition) -> Tour {
  fn(_) { Planned }
}

/// A tour's answer: where it stands.
pub fn tour(
  storage: Storage(Tour, TourCommand, Tour),
) -> workflow.Defined(Tour, TourCommand, TourTimer, Tour, Nil) {
  shire.state_machine(
    named: contract.name("tour"),
    storage:,
    evolve: workflow.evolve,
  )
  |> shire.accepts_answering(
    tours(),
    decide: workflow.deciding(tour_decide),
    answer: fn(_command, state: Tour, _changes) { state },
  )
  |> shire.hears(
    [
      shire.on_answer(errands(), fn(asked: ErrandCommand, came) {
        Returned(asked.errand, came)
      }),
    ],
    react: workflow.reacting(tour_react),
  )
  |> shire.timers(codec: codecs.term(), fire: workflow.reacting(tour_fire))
}
