//// Each row of the switch's table: the stage, what happens, and the stage after
//// it. What is not listed here is refused, which the last tests go through.

import contracts/ids.{Household}
import contracts/internal.{Ours}
import contracts/month.{Month}
import contracts/switch.{
  type Command, type Months, type Stage, Active, Approve, AsOffered, AskingGrid,
  AwaitingBoth, AwaitingDebt, AwaitingMeter, ByGrid, Checking, Clear, Corrected,
  DebtAnswered, Fixed, GoOn, GridAccepted, GridAnswered, GridRefused,
  GridTooLate, GridUndone, Large, LargeDebt, LatePayment, MeterAnswered,
  MonthCorrected, NoNightMeter, NotNow, NotReviewed, Outdated, PaymentOverdue,
  Ready, Refused, Reject, Rejected, Review, Reviewed, Scheduled, Small,
  SmallDebt, Start, Switch, Switching, TakeBack, TimeUp, Unable, Unclear,
  Undoing, Unread, Withdraw, Withdrawn,
}
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

const h = Household("h1")

const january = Month(24_312)

const february = Month(24_313)

const march = Month(24_314)

const april = Month(24_315)

/// Everything below happens in the middle of March.
fn now() -> Timestamp {
  timestamp.add(month.start(march), duration.hours(14 * 24))
}

fn debt(answer) {
  DebtAnswered(h, 7, answer)
}

fn meter(answer) {
  MeterAnswered(h, 7, answer)
}

fn grid(answer) {
  GridAnswered(h, 7, answer)
}

fn late() {
  PaymentOverdue(h, january)
}

fn withdraw() {
  Withdraw(h, 7)
}

fn time_up() {
  TimeUp(h, Ours)
}

/// What a command makes of the household's seventh switch.
fn after(stage: Stage, command: Command) -> Result(Stage, switch.Refusal) {
  case told(Some(Switch(7, stage)), months(command, Corrected), command) {
    Ok(Switch(number, stage)) -> {
      assert number == 7
      Ok(stage)
    }
    Error(refusal) -> Error(refusal)
  }
}

fn told(switch, months: Months, command: Command) {
  switch.decide(switch, months, command, now(), month.start)
}

fn months(command: Command, months: Months) -> Months {
  case command {
    MonthCorrected(..) -> months
    _ -> Unread
  }
}

fn steps(
  from: Stage,
  commands: List(Command),
) -> Result(Stage, switch.Refusal) {
  list.try_fold(commands, from, after)
}

fn asked() -> Stage {
  Checking(AwaitingBoth, None)
}

// --- Start -----------------------------------------------------------------

pub fn the_first_switch_starts_with_both_questions_test() {
  assert told(None, AsOffered, Start(h, 1, Ours)) == Ok(Switch(1, asked()))
}

pub fn after_an_end_the_next_one_starts_test() {
  use stage <- list.each(ends())
  assert told(Some(Switch(7, stage)), AsOffered, Start(h, 8, Ours))
    == Ok(Switch(8, asked()))
  // The number has to rise.
  assert told(Some(Switch(7, stage)), AsOffered, Start(h, 7, Ours))
    == Error(switch.AnotherNumber(7))
}

pub fn no_second_one_starts_beside_an_open_one_test() {
  use stage <- list.each(open())
  assert told(Some(Switch(7, stage)), AsOffered, Start(h, 8, Ours))
    == Error(switch.SwitchOpen)
}

pub fn a_month_corrected_since_the_acceptance_ends_it_at_the_start_test() {
  assert told(None, Corrected, Start(h, 1, Ours)) == Ok(Switch(1, Outdated))
}

// --- Checking --------------------------------------------------------------

/// Whichever answer comes first.
fn both(one: Command, other: Command) -> Stage {
  let assert Ok(there) = steps(asked(), [one, other])
  let assert Ok(back) = steps(asked(), [other, one])
  assert there == back
  there
}

pub fn a_large_debt_refuses_at_once_test() {
  let refused = Refused(LargeDebt(90_000))
  assert after(asked(), debt(Large(90_000))) == Ok(refused)
  assert steps(asked(), [meter(Ready), debt(Large(90_000))]) == Ok(refused)
  // The other answer comes after the end.
  assert after(refused, meter(Ready)) == Error(NotNow)
}

pub fn no_meter_refuses_at_once_test() {
  assert after(asked(), meter(Unable)) == Ok(Refused(NoNightMeter))
  assert steps(asked(), [debt(Clear), meter(Unable)])
    == Ok(Refused(NoNightMeter))
  assert steps(asked(), [debt(Small(500)), meter(Unable)])
    == Ok(Refused(NoNightMeter))
  assert after(Refused(NoNightMeter), debt(Clear)) == Error(NotNow)
}

pub fn each_answer_is_kept_until_the_other_comes_test() {
  assert after(asked(), debt(Clear)) == Ok(Checking(AwaitingMeter(None), None))
  assert after(asked(), debt(Small(500)))
    == Ok(Checking(AwaitingMeter(Some(500)), None))
  assert after(asked(), meter(Ready)) == Ok(Checking(AwaitingDebt, None))
}

pub fn a_small_debt_goes_to_review_test() {
  assert both(debt(Small(500)), meter(Ready)) == Review(SmallDebt(500))
}

pub fn all_clear_asks_the_grid_test() {
  assert both(debt(Clear), meter(Ready)) == AskingGrid(Switching(GoOn))
}

pub fn an_overdue_payment_goes_to_review_whenever_it_is_heard_test() {
  let review = Ok(Review(LatePayment(january)))
  use answer <- list.each([Clear, Small(500)])
  assert steps(asked(), [late(), debt(answer), meter(Ready)]) == review
  assert steps(asked(), [late(), meter(Ready), debt(answer)]) == review
  assert steps(asked(), [debt(answer), late(), meter(Ready)]) == review
  assert steps(asked(), [meter(Ready), late(), debt(answer)]) == review
}

pub fn a_question_is_answered_once_test() {
  assert steps(asked(), [debt(Clear), debt(Large(90_000))]) == Error(NotNow)
  assert steps(asked(), [meter(Ready), meter(Unable)]) == Error(NotNow)
}

pub fn while_checking_the_household_withdraws_or_a_month_is_corrected_test() {
  use stage <- list.each(checking())
  assert after(stage, withdraw()) == Ok(Withdrawn)
  assert after(stage, MonthCorrected(h, Ours)) == Ok(Outdated)
}

// --- Review ----------------------------------------------------------------

pub fn a_person_or_the_deadline_ends_the_review_test() {
  use stage <- list.each(reviews())
  assert after(stage, Reviewed(h, 7, Approve))
    == Ok(AskingGrid(Switching(GoOn)))
  assert after(stage, Reviewed(h, 7, Reject)) == Ok(Refused(Rejected))
  assert after(stage, time_up()) == Ok(Refused(NotReviewed))
  assert after(stage, withdraw()) == Ok(Withdrawn)
  assert after(stage, MonthCorrected(h, Ours)) == Ok(Outdated)
}

pub fn the_reviewer_sees_a_payment_that_is_late_by_then_test() {
  assert after(Review(SmallDebt(500)), late())
    == Ok(Review(LatePayment(january)))
  assert after(Review(LatePayment(february)), late()) == Error(NotNow)
}

// --- AskingGrid and Unclear ------------------------------------------------

/// The late answer counts as one in time does.
fn asking() -> List(fn(switch.Question) -> Stage) {
  [AskingGrid, Unclear]
}

pub fn the_grid_accepts_or_refuses_test() {
  use stage <- list.each(asking())
  assert after(stage(Switching(GoOn)), grid(GridAccepted))
    == Ok(Scheduled(april))
  assert after(stage(Switching(GoOn)), grid(GridRefused)) == Ok(Refused(ByGrid))
}

pub fn a_withdrawal_waits_for_the_grid_test() {
  use stage <- list.each(asking())
  use command <- list.each([withdraw(), late()])
  let withdrawn = stage(Switching(TakeBack))
  assert after(stage(Switching(GoOn)), command) == Ok(withdrawn)
  assert after(withdrawn, command) == Error(NotNow)
  assert after(withdrawn, grid(GridAccepted)) == Ok(AskingGrid(Undoing(april)))
  assert after(withdrawn, grid(GridRefused)) == Ok(Refused(ByGrid))
}

pub fn silence_makes_it_unclear_test() {
  use question <- list.each(questions())
  assert after(AskingGrid(question), time_up()) == Ok(Unclear(question))
  assert after(Unclear(question), time_up()) == Error(NotNow)
}

// --- Scheduled and Undoing -------------------------------------------------

pub fn on_the_first_of_the_month_it_is_active_test() {
  assert after(Scheduled(april), time_up()) == Ok(Active(april))
}

pub fn a_scheduled_one_is_undone_test() {
  use command <- list.each([withdraw(), late()])
  assert after(Scheduled(april), command) == Ok(AskingGrid(Undoing(april)))
}

pub fn the_grid_undid_it_test() {
  use stage <- list.each(asking())
  assert after(stage(Undoing(april)), grid(GridUndone)) == Ok(Withdrawn)
}

pub fn too_late_to_undo_test() {
  use stage <- list.each(asking())
  assert after(stage(Undoing(april)), grid(GridTooLate)) == Ok(Fixed(april))
  // The first of March has passed.
  assert after(stage(Undoing(march)), grid(GridTooLate)) == Ok(Active(march))
}

/// A second order to undo it would take the first one's answer for its own, if
/// that comes twice.
pub fn the_grid_is_asked_once_to_undo_test() {
  assert after(Fixed(april), time_up()) == Ok(Active(april))
  use command <- list.each([withdraw(), late(), grid(GridTooLate)])
  assert after(Fixed(april), command) == Error(NotNow)
}

pub fn an_answer_to_the_other_question_is_refused_test() {
  use stage <- list.each(asking())
  use answer <- list.each([GridUndone, GridTooLate])
  assert after(stage(Switching(GoOn)), grid(answer)) == Error(NotNow)
  assert after(stage(Switching(TakeBack)), grid(answer)) == Error(NotNow)
}

pub fn a_second_answer_to_the_first_question_is_refused_test() {
  use stage <- list.each([Scheduled(april), ..list.map(asking(), undoing)])
  use answer <- list.each([GridAccepted, GridRefused])
  assert after(stage, grid(answer)) == Error(NotNow)
}

fn undoing(stage: fn(switch.Question) -> Stage) -> Stage {
  stage(Undoing(april))
}

// --- what is refused -------------------------------------------------------

pub fn nothing_happens_before_the_first_switch_test() {
  use command <- list.each(commands(1))
  assert told(None, Corrected, command) == Error(switch.NoSwitch)
}

pub fn an_old_number_is_refused_in_every_stage_test() {
  use stage <- list.each(list.append(open(), ends()))
  use command <- list.each(numbered(6))
  assert told(Some(Switch(7, stage)), Unread, command)
    == Error(switch.AnotherNumber(7))
}

pub fn an_end_is_an_end_test() {
  use stage <- list.each(ends())
  use command <- list.each(commands(7))
  assert after(stage, command) == Error(NotNow)
}

pub fn a_month_that_is_as_offered_changes_nothing_test() {
  use stage <- list.each(list.append(open(), ends()))
  assert told(Some(Switch(7, stage)), AsOffered, MonthCorrected(h, Ours))
    == Error(NotNow)
}

/// What each open stage takes. Every other command is refused, so a stage that
/// takes one more shows here.
pub fn a_stage_takes_only_what_the_table_says_test() {
  let taken = fn(stage: Stage) {
    list.count(commands(7), fn(command) {
      after(stage, command) != Error(NotNow)
    })
  }
  assert list.map(open(), fn(stage) { #(stage, taken(stage)) })
    == [
      // Three debts, two meters, withdraw, overdue, corrected.
      #(asked(), 8),
      #(Checking(AwaitingBoth, Some(january)), 7),
      #(Checking(AwaitingDebt, None), 6),
      #(Checking(AwaitingMeter(None), None), 5),
      #(Checking(AwaitingMeter(Some(500)), None), 5),
      // Two verdicts, withdraw, overdue, corrected, the deadline.
      #(Review(SmallDebt(500)), 6),
      #(Review(LatePayment(january)), 5),
      // Two answers, withdraw, overdue, the deadline.
      #(AskingGrid(Switching(GoOn)), 5),
      #(AskingGrid(Switching(TakeBack)), 3),
      #(AskingGrid(Undoing(april)), 3),
      #(Unclear(Switching(GoOn)), 4),
      #(Unclear(Switching(TakeBack)), 2),
      #(Unclear(Undoing(april)), 2),
      // Withdraw, overdue, the deadline.
      #(Scheduled(april), 3),
      #(Fixed(april), 1),
    ]
}

/// Every command but `Start`.
fn commands(number: Int) -> List(Command) {
  [late(), MonthCorrected(h, Ours), time_up(), ..numbered(number)]
}

fn numbered(number: Int) -> List(Command) {
  list.flatten([
    list.map([Clear, Small(500), Large(90_000)], DebtAnswered(h, number, _)),
    list.map([Ready, Unable], MeterAnswered(h, number, _)),
    list.map([Approve, Reject], Reviewed(h, number, _)),
    list.map([GridAccepted, GridRefused, GridUndone, GridTooLate], GridAnswered(
      h,
      number,
      _,
    )),
    [Withdraw(h, number)],
  ])
}

fn checking() -> List(Stage) {
  [
    asked(),
    Checking(AwaitingBoth, Some(january)),
    Checking(AwaitingDebt, None),
    Checking(AwaitingMeter(None), None),
    Checking(AwaitingMeter(Some(500)), None),
  ]
}

fn reviews() -> List(Stage) {
  [Review(SmallDebt(500)), Review(LatePayment(january))]
}

fn questions() -> List(switch.Question) {
  [Switching(GoOn), Switching(TakeBack), Undoing(april)]
}

fn open() -> List(Stage) {
  list.flatten([
    checking(),
    reviews(),
    list.map(questions(), AskingGrid),
    list.map(questions(), Unclear),
    [Scheduled(april), Fixed(april)],
  ])
}

fn ends() -> List(Stage) {
  [
    Active(april),
    Refused(LargeDebt(90_000)),
    Refused(NoNightMeter),
    Refused(Rejected),
    Refused(NotReviewed),
    Refused(ByGrid),
    Withdrawn,
    Outdated,
  ]
}
