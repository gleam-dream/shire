//// The rules by which a household is switched over to the tariff of an offer
//// that it accepted. They are plain functions; `contracts` says what each stage
//// sends and how long it waits.

import contracts/ids.{type Household}
import contracts/internal.{type Ours}
import contracts/month.{type Month}
import gleam/bool
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/time/timestamp.{type Timestamp}

/// The household's latest switch. The number rises with each one, and the
/// accepted offer has it too.
pub type Switch {
  Switch(number: Int, stage: Stage)
}

pub type Stage {
  /// Both questions are asked. A payment that is heard to be overdue meanwhile
  /// waits here for the review.
  Checking(checks: Checks, overdue: Option(Month))
  /// A person decides.
  Review(concern: Concern)
  AskingGrid(Question)
  /// The grid operator has not answered in time. A person asks by telephone, and
  /// a late answer still counts.
  Unclear(Question)
  Scheduled(from: Month)
  /// It is too late to undo it. The grid operator is not asked a second time: a
  /// repeated answer to the first question would pass for one to the second.
  Fixed(from: Month)
  /// This and the three below are ends.
  Active(from: Month)
  Refused(Reason)
  Withdrawn
  /// A month that the offer was computed from has been corrected.
  Outdated
}

/// Which answers are still to come, and what the other one said.
pub type Checks {
  AwaitingBoth
  /// The meter is ready.
  AwaitingDebt
  /// The debt is known, and small if there is one.
  AwaitingMeter(small_debt: Option(Int))
}

pub type Concern {
  SmallDebt(cents: Int)
  /// It outweighs a small debt, of which it is a part.
  LatePayment(month: Month)
}

pub type Question {
  Switching(Wish)
  Undoing(from: Month)
}

pub type Wish {
  GoOn
  /// To be undone as soon as the grid operator has accepted.
  TakeBack
}

pub type Reason {
  LargeDebt(cents: Int)
  NoNightMeter
  Rejected
  NotReviewed
  ByGrid
}

pub type Command {
  Start(household: Household, number: Int, by: Ours)
  DebtAnswered(household: Household, number: Int, debt: Debt)
  MeterAnswered(household: Household, number: Int, meter: Meter)
  Reviewed(household: Household, number: Int, verdict: Verdict)
  /// From the grid operator, or from a person who asked by telephone.
  GridAnswered(household: Household, number: Int, answer: GridAnswer)
  Withdraw(household: Household, number: Int)
  PaymentOverdue(household: Household, month: Month)
  MonthCorrected(household: Household, by: Ours)
  /// The one deadline of a switch. The stage says what it means.
  TimeUp(household: Household, by: Ours)
}

pub type Debt {
  Clear
  Small(cents: Int)
  Large(cents: Int)
}

pub type Meter {
  Ready
  Unable
}

pub type Verdict {
  Approve
  Reject
}

pub type GridAnswer {
  GridAccepted
  GridRefused
  GridUndone
  GridTooLate
}

pub type Refusal {
  NoSwitch
  SwitchOpen
  /// The command is for another switch than the latest, which has this number.
  AnotherNumber(latest: Int)
  /// The stage does not take the command, or no longer.
  NotNow
}

/// The fact: how the months of the accepted offer compare with those known now.
pub type Months {
  Unread
  AsOffered
  Corrected
}

/// `first_day` says when a month begins.
pub fn decide(
  switch: Option(Switch),
  months: Months,
  command: Command,
  now: Timestamp,
  first_day: fn(Month) -> Timestamp,
) -> Result(Switch, Refusal) {
  case switch, command {
    None, Start(number:, ..) -> Ok(start(number, months))
    None, _ -> Error(NoSwitch)
    Some(latest), Start(number:, ..) -> {
      use <- bool.guard(is_open(latest.stage), Error(SwitchOpen))
      use <- bool.guard(
        number <= latest.number,
        Error(AnotherNumber(latest.number)),
      )
      Ok(start(number, months))
    }
    Some(Switch(number:, stage:)), _ -> {
      let meant = option.unwrap(number_of(command), number)
      use <- bool.guard(meant != number, Error(AnotherNumber(number)))
      next(stage, months, command, now, first_day)
      |> result.map(Switch(number, _))
    }
  }
}

pub fn is_open(stage: Stage) -> Bool {
  case stage {
    Active(_) | Refused(_) | Withdrawn | Outdated -> False
    Checking(..)
    | Review(_)
    | AskingGrid(_)
    | Unclear(_)
    | Scheduled(_)
    | Fixed(_) -> True
  }
}

fn start(number: Int, months: Months) -> Switch {
  case months {
    // It was corrected after the acceptance and before this turn.
    Corrected -> Switch(number, Outdated)
    AsOffered | Unread -> Switch(number, Checking(AwaitingBoth, overdue: None))
  }
}

/// What an application says names the switch that it means.
fn number_of(command: Command) -> Option(Int) {
  case command {
    Start(number:, ..)
    | DebtAnswered(number:, ..)
    | MeterAnswered(number:, ..)
    | Reviewed(number:, ..)
    | GridAnswered(number:, ..)
    | Withdraw(number:, ..) -> Some(number)
    PaymentOverdue(..) | MonthCorrected(..) | TimeUp(..) -> None
  }
}

fn next(
  stage: Stage,
  months: Months,
  command: Command,
  now: Timestamp,
  first_day: fn(Month) -> Timestamp,
) -> Result(Stage, Refusal) {
  case stage, command {
    Checking(checks:, overdue:), DebtAnswered(debt:, ..) ->
      case checks, debt {
        AwaitingMeter(_), _ -> Error(NotNow)
        AwaitingBoth, Large(cents) | AwaitingDebt, Large(cents) ->
          Ok(Refused(LargeDebt(cents)))
        AwaitingBoth, Clear -> Ok(Checking(AwaitingMeter(None), overdue))
        AwaitingBoth, Small(cents) ->
          Ok(Checking(AwaitingMeter(Some(cents)), overdue))
        AwaitingDebt, Clear -> Ok(checked(None, overdue))
        AwaitingDebt, Small(cents) -> Ok(checked(Some(cents), overdue))
      }
    Checking(checks:, overdue:), MeterAnswered(meter:, ..) ->
      case checks, meter {
        AwaitingDebt, _ -> Error(NotNow)
        AwaitingBoth, Unable | AwaitingMeter(_), Unable ->
          Ok(Refused(NoNightMeter))
        AwaitingBoth, Ready -> Ok(Checking(AwaitingDebt, overdue))
        AwaitingMeter(small_debt), Ready -> Ok(checked(small_debt, overdue))
      }
    Checking(checks:, overdue: None), PaymentOverdue(month:, ..) ->
      Ok(Checking(checks, overdue: Some(month)))
    Checking(..), Withdraw(..) | Review(_), Withdraw(..) -> Ok(Withdrawn)
    Checking(..), MonthCorrected(..)
    | Review(_), MonthCorrected(..)
      if months == Corrected
    -> Ok(Outdated)

    Review(_), Reviewed(verdict: Approve, ..) -> Ok(AskingGrid(Switching(GoOn)))
    Review(_), Reviewed(verdict: Reject, ..) -> Ok(Refused(Rejected))
    Review(_), TimeUp(..) -> Ok(Refused(NotReviewed))
    Review(SmallDebt(_)), PaymentOverdue(month:, ..) ->
      Ok(Review(LatePayment(month)))

    AskingGrid(question), GridAnswered(answer:, ..)
    | Unclear(question), GridAnswered(answer:, ..)
    -> answered(question, answer, now, first_day)
    AskingGrid(question), TimeUp(..) -> Ok(Unclear(question))
    AskingGrid(Switching(GoOn)), Withdraw(..)
    | AskingGrid(Switching(GoOn)), PaymentOverdue(..)
    -> Ok(AskingGrid(Switching(TakeBack)))
    Unclear(Switching(GoOn)), Withdraw(..)
    | Unclear(Switching(GoOn)), PaymentOverdue(..)
    -> Ok(Unclear(Switching(TakeBack)))

    Scheduled(from), TimeUp(..) | Fixed(from), TimeUp(..) -> Ok(Active(from))
    Scheduled(from), Withdraw(..) | Scheduled(from), PaymentOverdue(..) ->
      Ok(AskingGrid(Undoing(from)))

    _, _ -> Error(NotNow)
  }
}

/// Both answers are in, and neither refuses.
fn checked(small_debt: Option(Int), overdue: Option(Month)) -> Stage {
  case overdue, small_debt {
    Some(month), _ -> Review(LatePayment(month))
    None, Some(cents) -> Review(SmallDebt(cents))
    None, None -> AskingGrid(Switching(GoOn))
  }
}

fn answered(
  question: Question,
  answer: GridAnswer,
  now: Timestamp,
  first_day: fn(Month) -> Timestamp,
) -> Result(Stage, Refusal) {
  case question, answer {
    Switching(GoOn), GridAccepted -> Ok(Scheduled(month.after(now)))
    Switching(TakeBack), GridAccepted ->
      Ok(AskingGrid(Undoing(month.after(now))))
    Switching(_), GridRefused -> Ok(Refused(ByGrid))
    Undoing(_), GridUndone -> Ok(Withdrawn)
    Undoing(from), GridTooLate ->
      case timestamp.compare(first_day(from), now) {
        order.Gt -> Ok(Fixed(from))
        order.Lt | order.Eq -> Ok(Active(from))
      }
    Switching(_), GridUndone
    | Switching(_), GridTooLate
    | Undoing(_), GridAccepted
    | Undoing(_), GridRefused
    -> Error(NotNow)
  }
}
