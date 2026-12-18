//// Test support: three workflows, two asking the first. An errand, one
//// partition per errand, starts and waits for its work until a deadline:
//// done in time, it rests done; past its deadline, it rests lapsed; done
//// after it lapsed, it corrects its record to done late. A trip, one
//// partition per trip, asks an errand to start and waits a day for its
//// answer: it rests with what the errand answered, or gives up. A tour,
//// one partition per tour, asks several errands in one move and waits a
//// day: it rests joined when the last of them answers, or gives up with
//// what came back; what it does with an answer after it gave up is its
//// rule for late answers (`AfterGivingUp`).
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
    named: contract.inbox_name(errands()),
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
    named: contract.inbox_name(trips()),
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
  /// Gave up with `out` still out, and what came back of the others.
  Abandoned(out: List(String), back: List(#(String, Errand)))
}

/// What a tour that gave up does with an errand's answer that comes after.
pub type AfterGivingUp {
  /// Keeps its record as it was.
  Ignores
  /// Keeps resting, its record corrected: the errand came back.
  Records
  /// Waits again, a new day, for the errands still out; the last of them
  /// rests it joined.
  Resumes
  /// Cannot take it: it is set aside for a person.
  Refuses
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
  late: AfterGivingUp,
  state: Tour,
  at: Timestamp,
  heard: TourHeard,
) -> Result(Next(Tour, TourTimer), String) {
  case state, heard {
    Out(out:, back:), Returned(errand:, came: contract.Answered(errand_state))
    ->
      case list.contains(out, errand) {
        False -> Ok(Keep(state, []))
        True -> {
          let #(out, back) = came_back(out, back, errand, errand_state)
          // The join: the last answer rests the run; any other keeps it
          // waiting on its deadline.
          case out {
            [] -> Ok(Rest(Joined(back), []))
            _ -> Ok(Keep(Out(out:, back:), []))
          }
        }
      }
    Out(out:, back:), Returned(..) -> Ok(Rest(Abandoned(out:, back:), []))
    Abandoned(out:, back:),
      Returned(errand:, came: contract.Answered(errand_state))
    ->
      case list.contains(out, errand) {
        False -> Ok(Keep(state, []))
        True -> {
          let #(out, back) = came_back(out, back, errand, errand_state)
          case late, out {
            Ignores, _ -> Ok(Keep(state, []))
            Records, _ -> Ok(Keep(Abandoned(out:, back:), []))
            Resumes, [] -> Ok(Rest(Joined(back), []))
            Resumes, _ ->
              Ok(
                Wait(
                  Out(out:, back:),
                  until: workflow.deadline(
                    at: timestamp.add(at, duration.hours(24)),
                    fires: Abandon,
                  ),
                  effects: [],
                ),
              )
            Refuses, _ ->
              Error("the tour gave up before " <> errand <> " came back")
          }
        }
      }
    _, _ -> Ok(Keep(state, []))
  }
}

/// `errand` come back as `errand_state`: no longer out, and last of those
/// back.
fn came_back(
  out: List(String),
  back: List(#(String, Errand)),
  errand: String,
  errand_state: Errand,
) -> #(List(String), List(#(String, Errand))) {
  #(
    list.filter(out, fn(one) { one != errand }),
    list.append(back, [#(errand, errand_state)]),
  )
}

fn tour_fire(
  state: Tour,
  _at: Timestamp,
  timer: TourTimer,
) -> Result(Next(Tour, TourTimer), String) {
  case state, timer {
    Out(out:, back:), Abandon -> Ok(Rest(Abandoned(out:, back:), []))
    _, _ -> Ok(Keep(state, []))
  }
}

pub fn tour_initial() -> fn(contract.Partition) -> Tour {
  fn(_) { Planned }
}

/// A tour's answer: where it stands. `late`: what it does with an answer
/// that comes after it gave up.
pub fn tour(
  storage: Storage(Tour, TourCommand, Tour),
  late late: AfterGivingUp,
) -> workflow.Defined(Tour, TourCommand, TourTimer, Tour, Nil) {
  shire.state_machine(
    named: contract.inbox_name(tours()),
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
    react: workflow.reacting(fn(state, at, heard) {
      tour_react(late, state, at, heard)
    }),
  )
  |> shire.timers(codec: codecs.term(), fire: workflow.reacting(tour_fire))
}
