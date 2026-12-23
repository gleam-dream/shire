//// A household's bill for a month. It waits for a use and a tariff, which come
//// in any order. What changes afterwards adds a line and never alters one, so
//// the lines always add up to the price of the use and the tariff we know.

import billing/price.{type Tariff, type Use, Use, price}
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/time/timestamp.{type Timestamp}
import shire/codec.{type Codec}
import shire/event.{type Event}
import shire/port.{type Step}
import shire/workflow.{
  type Deadline, type Decision, type Effect, type Outlet, Accept, Refuse, Unless,
}

pub type Bill {
  /// It has a use, and no tariff yet.
  Waiting(used: Use)
  /// The first line is the bill, and the others are its corrections.
  Billed(used: Use, lines: List(Line), paid: Int, stage: Stage)
}

/// What made the line, and what it adds, which is less than nothing where the
/// month got cheaper.
pub type Line {
  Line(version: Int, tariff: String, cents: Int)
}

pub type Stage {
  Issued(due: Timestamp)
  Overdue(due: Timestamp)
  /// Metering was asked, and owes the answer. Until it comes, no other command
  /// ends this stage, so there is never a second question.
  Disputed
  /// Nothing is owed. If more was paid than billed, the rest is a credit.
  Paid
}

/// A month is counted from January of the year 0: 24314 is March 2026.
pub type Command {
  Heard(household: String, month: Int, used: Use)
  /// Another tariff may be the month's now. `account` sends it.
  Reprice(household: String, month: Int)
  /// The reference is the bank's.
  Pay(household: String, month: Int, reference: String, cents: Int)
  Dispute(household: String, month: Int)
  Answered(household: String, month: Int, verdict: Verdict)
  /// Only the deadline sends it.
  FallDue(household: String, month: Int, by: Clock)
}

/// Nobody outside this module can make one.
pub opaque type Clock {
  Clock
}

/// What metering says of a disputed month. A new version changes the bill when
/// it is heard, which may be before the verdict or after it.
pub type Verdict {
  Confirmed
  Changed(version: Int)
  CannotTell
}

pub type Refusal {
  InvalidMonth
  InvalidUse
  InvalidPayment
  /// This version or a later one was heard before.
  Outdated
  /// The month's price is what it was.
  Unchanged
  NotBilled
  /// It is paid or disputed.
  NotOpen
  NotDisputed
  /// The bank's reference was recorded before, for this bill or another.
  KnownReference
}

/// What metering is asked.
pub type Doubt {
  Doubt(household: String, month: Int)
}

/// What goes to the household by post, in cents.
pub type Letter {
  Bill(household: String, month: Int, cents: Int)
  Correction(household: String, month: Int, cents: Int)
  CreditNote(household: String, month: Int, cents: Int)
}

/// What is announced. A bill can be overdue again after a dispute or a
/// correction, and then it has another due time.
pub type PaymentOverdue {
  PaymentOverdue(household: String, month: Int, due: Timestamp)
}

pub fn lines(bill: Bill) -> List(Line) {
  case bill {
    Waiting(_) -> []
    Billed(lines:, ..) -> lines
  }
}

/// What the month costs.
pub fn total(bill: Bill) -> Int {
  int.sum(list.map(lines(bill), fn(line) { line.cents }))
}

/// What is still to be paid. It is below 0 if the household has a credit.
pub fn owed(bill: Bill) -> Int {
  case bill {
    Waiting(_) -> 0
    Billed(paid:, ..) -> total(bill) - paid
  }
}

/// What the bill adds to a debt: what is overdue, or less than nothing for a
/// credit. A bill that is within its time or in dispute adds nothing.
pub fn past_due(bill: Bill) -> Int {
  case bill {
    Billed(stage: Overdue(_), ..) | Billed(stage: Paid, ..) -> owed(bill)
    Billed(stage: Issued(_), ..) | Billed(stage: Disputed, ..) | Waiting(_) -> 0
  }
}

/// The fact is the tariff that the household has in this month. `due` is when a
/// bill has to be paid that is sent now.
pub fn decide(
  bill: Option(Bill),
  tariff: Option(Tariff),
  command: Command,
  due: Timestamp,
) -> Decision(Nil, Bill, Refusal) {
  case command, bill {
    Heard(month:, ..), _ if month < 0 || month > 119_999 -> Refuse(InvalidMonth)
    Heard(used:, ..), Some(old) if used.version <= old.used.version ->
      Refuse(Outdated)
    Heard(used:, ..), _ ->
      case
        used.version > 0
        && list.all([used.day_kwh, used.night_kwh, used.version], fits)
      {
        True -> Accept(Nil, revise(bill, used, tariff, due))
        False -> Refuse(InvalidUse)
      }

    Reprice(..), Some(old) -> {
      let revised = revise(bill, old.used, tariff, due)
      use <- bool.guard(revised == old, Refuse(Unchanged))
      Accept(Nil, revised)
    }

    Pay(cents:, ..), Some(Billed(paid:, stage:, ..) as old) -> {
      use <- bool.guard(cents == 0 || !fits(cents), Refuse(InvalidPayment))
      let bill = Billed(..old, paid: paid + cents)
      let stage = case stage, owed(bill) <= 0 {
        Issued(_), True | Overdue(_), True -> Paid
        _, _ -> stage
      }
      Accept(Nil, Billed(..bill, stage:))
      |> Unless(constraint: "payments_reference_once", refusal: KnownReference)
    }

    Dispute(..), Some(Billed(stage: Issued(_), ..) as old)
    | Dispute(..), Some(Billed(stage: Overdue(_), ..) as old)
    -> Accept(Nil, Billed(..old, stage: Disputed))
    Dispute(..), Some(Billed(..)) -> Refuse(NotOpen)

    Answered(..), Some(Billed(stage: Disputed, ..) as old) ->
      Accept(Nil, Billed(..old, stage: asked_to_pay(owed(old), due)))
    Answered(..), _ -> Refuse(NotDisputed)

    FallDue(..), Some(Billed(stage: Issued(due), ..) as old) ->
      Accept(Nil, Billed(..old, stage: Overdue(due)))
    FallDue(..), Some(Billed(..)) -> Refuse(NotOpen)

    Reprice(..), None | Pay(..), _ | Dispute(..), _ | FallDue(..), _ ->
      Refuse(NotBilled)
  }
}

/// The bill with the price of this use and tariff. A line more is a letter more,
/// and the household has the whole time again to pay.
fn revise(
  bill: Option(Bill),
  used: Use,
  tariff: Option(Tariff),
  due: Timestamp,
) -> Bill {
  case tariff, bill {
    // A tariff that has started is never taken back.
    None, Some(Billed(..) as old) -> Billed(..old, used:)
    None, _ -> Waiting(used)
    Some(tariff), Some(Billed(lines:, stage:, ..) as old) ->
      case price(used, tariff) - total(old) {
        0 -> Billed(..old, used:)
        cents -> {
          let line = Line(used.version, tariff.name, cents)
          let bill = Billed(..old, used:, lines: list.append(lines, [line]))
          case stage {
            Disputed -> bill
            Issued(_) | Overdue(_) | Paid ->
              Billed(..bill, stage: asked_to_pay(owed(bill), due))
          }
        }
      }
    Some(tariff), _ -> {
      let cents = price(used, tariff)
      let line = Line(used.version, tariff.name, cents)
      Billed(used:, lines: [line], paid: 0, stage: asked_to_pay(cents, due))
    }
  }
}

fn asked_to_pay(owed: Int, due: Timestamp) -> Stage {
  case owed > 0 {
    True -> Issued(due)
    False -> Paid
  }
}

/// Whether the column holds it.
fn fits(number: Int) -> Bool {
  number >= 0 && number <= 2_147_483_647
}

pub fn react(
  step: Step(Command, Option(Bill), Bill),
  letters letters: Outlet(Letter),
  doubts doubts: Outlet(Doubt),
  payment_overdue payment_overdue: Event(PaymentOverdue),
  fall_due fall_due: Deadline(Command, Command),
) -> List(Effect(Command)) {
  let #(household, month) = #(step.command.household, step.command.month)
  let sent = written(household, month, step.before, step.change)
  let stage = case step.change {
    Billed(stage: Issued(due), ..) -> [
      workflow.arm(fall_due, FallDue(household, month, Clock), due:),
    ]
    Billed(..) -> [workflow.disarm(fall_due)]
    Waiting(_) -> []
  }
  let told = case step.command, step.change {
    Dispute(..), _ -> [workflow.publish(doubts, Doubt(household, month))]
    FallDue(..), Billed(stage: Overdue(due), ..) -> [
      event.announce(payment_overdue, PaymentOverdue(household, month, due)),
    ]
    _, _ -> []
  }
  [
    workflow.in_order(list.map(sent, workflow.publish(letters, _))),
    ..list.append(stage, told)
  ]
}

/// The letters of one turn: each new line, and then what the household has got
/// back by it.
fn written(
  household: String,
  month: Int,
  before: Option(Bill),
  after: Bill,
) -> List(Letter) {
  let #(old_lines, old_credit) = case before {
    Some(bill) -> #(lines(bill), int.max(0, -owed(bill)))
    None -> #([], 0)
  }
  let new =
    list.drop(lines(after), list.length(old_lines))
    |> list.map(fn(line) {
      case old_lines {
        [] -> Bill(household, month, line.cents)
        _ -> Correction(household, month, line.cents)
      }
    })
  case int.max(0, -owed(after)) - old_credit {
    more if more > 0 -> list.append(new, [CreditNote(household, month, more)])
    _ -> new
  }
}

pub fn command() -> Codec(Command) {
  let month = codec.pair(codec.text, codec.integer)
  let used =
    codec.pair(codec.pair(codec.integer, codec.integer), codec.integer)
    |> codec.map(
      format: "use",
      into: fn(u: Use) { #(#(u.day_kwh, u.night_kwh), u.version) },
      from: fn(p) { Ok(Use(p.0.0, p.0.1, p.1)) },
    )
  let heard =
    codec.variant("heard", codec.pair(month, used), fn(c) {
      Heard(c.0.0, c.0.1, c.1)
    })
  let reprice = codec.variant("reprice", month, fn(c) { Reprice(c.0, c.1) })
  let pay =
    codec.variant(
      "pay",
      codec.pair(month, codec.pair(codec.text, codec.integer)),
      fn(c) { Pay(c.0.0, c.0.1, c.1.0, c.1.1) },
    )
  let dispute = codec.variant("dispute", month, fn(c) { Dispute(c.0, c.1) })
  let answered =
    codec.variant("answered", codec.pair(month, verdict()), fn(c) {
      Answered(c.0.0, c.0.1, c.1)
    })
  let fall_due =
    codec.variant("fall due", month, fn(c) { FallDue(c.0, c.1, Clock) })
  let cases = [
    codec.case_of(heard),
    codec.case_of(reprice),
    codec.case_of(pay),
    codec.case_of(dispute),
    codec.case_of(answered),
    codec.case_of(fall_due),
  ]
  use c <- codec.variants(cases)
  let month = #(c.household, c.month)
  case c {
    Heard(used:, ..) -> codec.tag(heard, #(month, used))
    Reprice(..) -> codec.tag(reprice, month)
    Pay(reference:, cents:, ..) -> codec.tag(pay, #(month, #(reference, cents)))
    Dispute(..) -> codec.tag(dispute, month)
    Answered(verdict:, ..) -> codec.tag(answered, #(month, verdict))
    FallDue(..) -> codec.tag(fall_due, month)
  }
}

fn verdict() -> Codec(Verdict) {
  let confirmed = codec.constant("confirmed", Confirmed)
  let changed = codec.variant("changed", codec.integer, Changed)
  let cannot_tell = codec.constant("cannot tell", CannotTell)
  let cases = [
    codec.case_of(confirmed),
    codec.case_of(changed),
    codec.case_of(cannot_tell),
  ]
  use verdict <- codec.variants(cases)
  case verdict {
    Confirmed -> codec.tag(confirmed, Nil)
    Changed(version) -> codec.tag(changed, version)
    CannotTell -> codec.tag(cannot_tell, Nil)
  }
}

pub fn refusal() -> Codec(Refusal) {
  codec.enum([
    #("invalid month", InvalidMonth),
    #("invalid use", InvalidUse),
    #("invalid payment", InvalidPayment),
    #("outdated", Outdated),
    #("unchanged", Unchanged),
    #("not billed", NotBilled),
    #("not open", NotOpen),
    #("not disputed", NotDisputed),
    #("known reference", KnownReference),
  ])
}

pub fn doubt() -> Codec(Doubt) {
  codec.pair(codec.text, codec.integer)
  |> codec.map(
    format: "doubt",
    into: fn(d: Doubt) { #(d.household, d.month) },
    from: fn(p) { Ok(Doubt(p.0, p.1)) },
  )
}

pub fn letter() -> Codec(Letter) {
  let body = codec.pair(codec.pair(codec.text, codec.integer), codec.integer)
  let bill = codec.variant("bill", body, fn(l) { Bill(l.0.0, l.0.1, l.1) })
  let correction =
    codec.variant("correction", body, fn(l) { Correction(l.0.0, l.0.1, l.1) })
  let credit_note =
    codec.variant("credit note", body, fn(l) { CreditNote(l.0.0, l.0.1, l.1) })
  let cases = [
    codec.case_of(bill),
    codec.case_of(correction),
    codec.case_of(credit_note),
  ]
  use letter <- codec.variants(cases)
  let body = #(#(letter.household, letter.month), letter.cents)
  case letter {
    Bill(..) -> codec.tag(bill, body)
    Correction(..) -> codec.tag(correction, body)
    CreditNote(..) -> codec.tag(credit_note, body)
  }
}

pub fn payment_overdue() -> Codec(PaymentOverdue) {
  codec.pair(codec.pair(codec.text, codec.integer), codec.timestamp)
  |> codec.map(
    format: "payment overdue",
    into: fn(o: PaymentOverdue) { #(#(o.household, o.month), o.due) },
    from: fn(p) { Ok(PaymentOverdue(p.0.0, p.0.1, p.1)) },
  )
}
