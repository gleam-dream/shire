//// A household's meter, and its exchange for one that counts the night apart.
//// Whoever asks whether a meter can do night prices is owed the answer while
//// an exchange is under way. There is an exchange exactly in the state
//// `Booked`, so one settlement answers everybody who asked.

import gleam/option.{type Option, None, Some}
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import shire/codec.{type Codec}
import shire/port.{type Step}
import shire/workflow.{
  type Deadline, type Decision, type Effect, Accept, Owe, Refuse, Settle,
}

pub type Meter {
  /// It counts day and night together.
  Basic
  /// The visitor comes to exchange it at `visit`, for the second and last time
  /// if nobody was at home before.
  Booked(visit: Timestamp, missed_before: Bool)
  /// It counts the night apart.
  Ready
  /// Nobody was at home twice. The next question books a visit again.
  Unable
}

pub type Command {
  Install(household: String, counts_night: Bool)
  /// Can this meter do night prices? The answer is yes, and a refusal is no.
  AskNight(household: String)
  Exchanged(household: String)
  /// Nobody was at home at this visit. The visitor says so, or the deadline,
  /// if nobody has reported.
  Missed(household: String, visit: Timestamp)
}

pub type Refusal {
  NoMeter
  HasMeter
  AlreadyReady
  /// The visit is over, or was never booked.
  NoSuchVisit
  /// Nobody was at home twice.
  NotExchanged
}

/// `until_visit` is from a question to the visit, and from one visit to the
/// next.
pub fn decide(
  meter: Option(Meter),
  command: Command,
  now: Timestamp,
  until_visit: Duration,
) -> Decision(Nil, Meter, Refusal) {
  case command, meter {
    Install(counts_night: True, ..), None -> Accept(Nil, Ready)
    Install(counts_night: False, ..), None -> Accept(Nil, Basic)
    Install(..), Some(_) -> Refuse(HasMeter)
    _, None -> Refuse(NoMeter)

    AskNight(_), Some(Ready) -> Accept(Nil, Ready)
    AskNight(_), Some(Booked(..) as booked) -> Owe(booked)
    AskNight(_), Some(Basic) | AskNight(_), Some(Unable) ->
      Owe(Booked(timestamp.add(now, until_visit), missed_before: False))

    Exchanged(_), Some(Ready) -> Refuse(AlreadyReady)
    Exchanged(_), Some(Booked(..)) -> Settle(Ok(Nil), Nil, Ready)
    Exchanged(_), Some(Basic) | Exchanged(_), Some(Unable) -> Accept(Nil, Ready)

    Missed(visit: missed, ..), Some(Booked(visit:, missed_before:))
      if missed == visit
    ->
      case missed_before {
        False ->
          Accept(
            Nil,
            Booked(timestamp.add(visit, until_visit), missed_before: True),
          )
        True -> Settle(Error(NotExchanged), Nil, Unable)
      }
    Missed(..), Some(_) -> Refuse(NoSuchVisit)
  }
}

/// If nobody has reported `to_report` after a visit, it was missed.
pub fn react(
  step: Step(Command, Option(Meter), Meter),
  unreported: Deadline(Command, Command),
  to_report: Duration,
) -> List(Effect(Command)) {
  case step.change {
    Booked(visit:, ..) -> [
      workflow.arm(
        unreported,
        Missed(step.command.household, visit),
        due: timestamp.add(visit, to_report),
      ),
    ]
    Basic | Ready | Unable -> [workflow.disarm(unreported)]
  }
}

pub fn command() -> Codec(Command) {
  let install =
    codec.variant("install", codec.pair(codec.text, codec.boolean), fn(c) {
      Install(c.0, c.1)
    })
  let ask = codec.variant("ask night", codec.text, AskNight)
  let exchanged = codec.variant("exchanged", codec.text, Exchanged)
  let missed =
    codec.variant("missed", codec.pair(codec.text, codec.timestamp), fn(c) {
      Missed(c.0, c.1)
    })
  let cases = [
    codec.case_of(install),
    codec.case_of(ask),
    codec.case_of(exchanged),
    codec.case_of(missed),
  ]
  use command <- codec.variants(cases)
  case command {
    Install(household, counts_night) ->
      codec.tag(install, #(household, counts_night))
    AskNight(household) -> codec.tag(ask, household)
    Exchanged(household) -> codec.tag(exchanged, household)
    Missed(household, visit) -> codec.tag(missed, #(household, visit))
  }
}

pub fn refusal() -> Codec(Refusal) {
  codec.enum([
    #("no meter", NoMeter),
    #("has meter", HasMeter),
    #("already ready", AlreadyReady),
    #("no such visit", NoSuchVisit),
    #("not exchanged", NotExchanged),
  ])
}
