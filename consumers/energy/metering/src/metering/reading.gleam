//// What a household used in a month: measured, or estimated if nobody read the
//// meter in time, and then corrected any number of times. Whoever doubts it is
//// owed an answer until a visitor has looked, or has not.

import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/time/calendar
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import shire/codec.{type Codec}
import shire/event.{type Event}
import shire/port.{type Step}
import shire/workflow.{
  type Deadline, type Decision, type Effect, Accept, Owe, Refuse, Settle,
}

pub type Kind {
  Measured
  Estimated
  Corrected
}

/// The version is 1 at first, and one more with each correction.
pub type Reading {
  Reading(day_kwh: Int, night_kwh: Int, kind: Kind, version: Int)
}

pub type Month {
  /// Somebody shall read the meter for it.
  Missing
  /// A visitor goes to look again while it is `verifying`.
  Known(reading: Reading, verifying: Bool)
}

/// What is announced with each version.
pub type UseKnown {
  UseKnown(household: String, month: Int, reading: Reading)
}

/// A month is counted from January of the year 0: 24314 is March 2026.
pub type Command {
  /// The month is about to be read. From here on it does not stay unknown.
  Expect(household: String, month: Int)
  /// The first number that was read, also after an estimate.
  Record(household: String, month: Int, day_kwh: Int, night_kwh: Int)
  Correct(household: String, month: Int, day_kwh: Int, night_kwh: Int)
  /// Is this month's number right?
  Verify(household: String, month: Int)
  /// The visitor found the number that we have. Another one is a `Correct`.
  Confirm(household: String, month: Int)
  /// Nobody has read the meter in time. Only the deadline sends it.
  Estimate(household: String, month: Int, by: Clock)
  /// Nobody has looked in time. Only the deadline sends it.
  GiveUp(household: String, month: Int, by: Clock)
}

/// Nobody outside this module can make one.
pub opaque type Clock {
  Clock
}

/// What can be said of the month's use after the command. It is what `Verify`
/// is owed.
pub type Answer {
  Confirmed
  Changed(version: Int)
  CannotTell
}

pub type Refusal {
  NoMeter
  InvalidMonth
  InvalidUse
  AlreadyExpected
  AlreadyRecorded
  NotRecorded
  Unchanged
  /// Nobody waits for a visitor.
  NotVerifying
}

/// Whether the household has a meter, and its last readings before the month.
pub type Facts {
  Facts(has_meter: Bool, earlier: List(Reading))
}

pub fn decide(
  month: Option(Month),
  facts: Facts,
  command: Command,
  _now: Timestamp,
) -> Decision(Answer, Month, Refusal) {
  use <- bool.guard(!facts.has_meter, Refuse(NoMeter))
  use <- bool.guard(
    command.month < 0 || command.month > 119_999,
    Refuse(InvalidMonth),
  )
  case command, month {
    Expect(..), None -> Accept(CannotTell, Missing)
    Expect(..), Some(_) -> Refuse(AlreadyExpected)

    Record(day_kwh: day, night_kwh: night, ..), None
    | Record(day_kwh: day, night_kwh: night, ..), Some(Missing)
    -> first(day, night, Measured)
    Record(day_kwh: day, night_kwh: night, ..),
      Some(Known(Reading(kind: Estimated, ..) as old, verifying))
    -> next(old, verifying, day, night)
    Record(..), Some(Known(..)) -> Refuse(AlreadyRecorded)

    Correct(day_kwh: day, night_kwh: night, ..), Some(Known(old, verifying)) ->
      case old.day_kwh == day && old.night_kwh == night {
        True -> Refuse(Unchanged)
        False -> next(old, verifying, day, night)
      }
    Verify(..), Some(Known(reading, _)) -> Owe(Known(reading, verifying: True))
    Correct(..), _ | Verify(..), _ -> Refuse(NotRecorded)

    Confirm(..), Some(Known(reading, verifying: True)) ->
      Settle(Ok(Confirmed), Confirmed, Known(reading, verifying: False))
    GiveUp(..), Some(Known(reading, verifying: True)) ->
      Settle(Ok(CannotTell), CannotTell, Known(reading, verifying: False))
    Confirm(..), _ | GiveUp(..), _ -> Refuse(NotVerifying)

    Estimate(..), Some(Missing) -> {
      let usual = fn(kwh: fn(Reading) -> Int) {
        // Without an earlier month this is 0, until somebody reads the meter.
        int.sum(list.map(facts.earlier, kwh)) / list.length(facts.earlier)
      }
      first(usual(fn(r) { r.day_kwh }), usual(fn(r) { r.night_kwh }), Estimated)
    }
    Estimate(..), _ -> Refuse(AlreadyRecorded)
  }
}

/// `to_read` is counted from the end of the month, and `to_look` from the first
/// question. A second one does not move it.
pub fn react(
  step: Step(Command, Option(Month), Month),
  now: Timestamp,
  use_known use_known: Event(UseKnown),
  estimate estimate: Deadline(Command, Command),
  to_read to_read: Duration,
  give_up give_up: Deadline(Command, Command),
  to_look to_look: Duration,
) -> List(Effect(Command)) {
  let #(household, month) = #(step.command.household, step.command.month)
  case step.change {
    Missing -> [
      workflow.arm(
        estimate,
        Estimate(household, month, Clock),
        due: timestamp.add(start(month + 1), to_read),
      ),
    ]
    Known(reading, verifying) -> {
      let #(old_version, was_verifying) = case step.before {
        Some(Known(old, verifying)) -> #(old.version, verifying)
        Some(Missing) | None -> #(0, False)
      }
      let announced = case reading.version == old_version {
        True -> []
        False -> [
          workflow.disarm(estimate),
          event.announce(use_known, UseKnown(household, month, reading)),
        ]
      }
      let visit = case was_verifying, verifying {
        False, True -> [
          workflow.arm(
            give_up,
            GiveUp(household, month, Clock),
            due: timestamp.add(now, to_look),
          ),
        ]
        True, False -> [workflow.disarm(give_up)]
        True, True | False, False -> []
      }
      list.append(announced, visit)
    }
  }
}

fn start(month: Int) -> Timestamp {
  let assert Ok(name) = calendar.month_from_int(month % 12 + 1)
  timestamp.from_calendar(
    calendar.Date(month / 12, name, 1),
    calendar.TimeOfDay(0, 0, 0, 0),
    calendar.utc_offset,
  )
}

fn first(day: Int, night: Int, kind: Kind) -> Decision(Answer, Month, Refusal) {
  use <- bool.guard(!fits(day) || !fits(night), Refuse(InvalidUse))
  let reading = Reading(day, night, kind, version: 1)
  Accept(Changed(1), Known(reading, verifying: False))
}

/// A further version is also what a visitor may have found.
fn next(
  old: Reading,
  verifying: Bool,
  day: Int,
  night: Int,
) -> Decision(Answer, Month, Refusal) {
  use <- bool.guard(!fits(day) || !fits(night), Refuse(InvalidUse))
  let version = old.version + 1
  let known = Known(Reading(day, night, Corrected, version:), verifying: False)
  case verifying {
    True -> Settle(Ok(Changed(version)), Changed(version), known)
    False -> Accept(Changed(version), known)
  }
}

/// Whether the column holds it.
fn fits(kwh: Int) -> Bool {
  kwh >= 0 && kwh <= 2_147_483_647
}

pub fn command() -> Codec(Command) {
  let month = codec.pair(codec.text, codec.integer)
  let used = codec.pair(month, codec.pair(codec.integer, codec.integer))
  let expect = codec.variant("expect", month, fn(c) { Expect(c.0, c.1) })
  let record =
    codec.variant("record", used, fn(c) { Record(c.0.0, c.0.1, c.1.0, c.1.1) })
  let correct =
    codec.variant("correct", used, fn(c) { Correct(c.0.0, c.0.1, c.1.0, c.1.1) })
  let verify = codec.variant("verify", month, fn(c) { Verify(c.0, c.1) })
  let confirm = codec.variant("confirm", month, fn(c) { Confirm(c.0, c.1) })
  let estimate =
    codec.variant("estimate", month, fn(c) { Estimate(c.0, c.1, Clock) })
  let give_up =
    codec.variant("give up", month, fn(c) { GiveUp(c.0, c.1, Clock) })
  let cases = [
    codec.case_of(expect),
    codec.case_of(record),
    codec.case_of(correct),
    codec.case_of(verify),
    codec.case_of(confirm),
    codec.case_of(estimate),
    codec.case_of(give_up),
  ]
  use c <- codec.variants(cases)
  let month = #(c.household, c.month)
  case c {
    Expect(..) -> codec.tag(expect, month)
    Record(day_kwh:, night_kwh:, ..) ->
      codec.tag(record, #(month, #(day_kwh, night_kwh)))
    Correct(day_kwh:, night_kwh:, ..) ->
      codec.tag(correct, #(month, #(day_kwh, night_kwh)))
    Verify(..) -> codec.tag(verify, month)
    Confirm(..) -> codec.tag(confirm, month)
    Estimate(..) -> codec.tag(estimate, month)
    GiveUp(..) -> codec.tag(give_up, month)
  }
}

pub fn answer() -> Codec(Answer) {
  let confirmed = codec.constant("confirmed", Confirmed)
  let changed = codec.variant("changed", codec.integer, Changed)
  let cannot_tell = codec.constant("cannot tell", CannotTell)
  let cases = [
    codec.case_of(confirmed),
    codec.case_of(changed),
    codec.case_of(cannot_tell),
  ]
  use answer <- codec.variants(cases)
  case answer {
    Confirmed -> codec.tag(confirmed, Nil)
    Changed(version) -> codec.tag(changed, version)
    CannotTell -> codec.tag(cannot_tell, Nil)
  }
}

pub fn refusal() -> Codec(Refusal) {
  codec.enum([
    #("no meter", NoMeter),
    #("invalid month", InvalidMonth),
    #("invalid use", InvalidUse),
    #("already expected", AlreadyExpected),
    #("already recorded", AlreadyRecorded),
    #("not recorded", NotRecorded),
    #("unchanged", Unchanged),
    #("not verifying", NotVerifying),
  ])
}

pub fn use_known() -> Codec(UseKnown) {
  let kind =
    codec.enum([
      #("measured", Measured),
      #("estimated", Estimated),
      #("corrected", Corrected),
    ])
  let reading =
    codec.pair(
      codec.pair(codec.integer, codec.integer),
      codec.pair(kind, codec.integer),
    )
    |> codec.map(
      format: "reading",
      into: fn(r: Reading) {
        #(#(r.day_kwh, r.night_kwh), #(r.kind, r.version))
      },
      from: fn(p) { Ok(Reading(p.0.0, p.0.1, p.1.0, p.1.1)) },
    )
  codec.pair(codec.pair(codec.text, codec.integer), reading)
  |> codec.map(
    format: "use known",
    into: fn(u: UseKnown) { #(#(u.household, u.month), u.reading) },
    from: fn(p) { Ok(UseKnown(p.0.0, p.0.1, p.1)) },
  )
  |> codec.initial("use known", _)
}
