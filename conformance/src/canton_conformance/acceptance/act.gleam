//// The reference flow's outcomes, on each backend: each order ends in one
//// recorded outcome, its money where the outcome says, and the
//// reconciliation clean. Driven by hand: `settle` runs what is pending,
//// and the manual clock stands in for every wait.

import canton.{Applied, Refused}
import canton/contract
import canton/memory
import canton/system
import canton/work
import canton_conformance/flow/app.{
  type App, Abandoned, Credit, Declined, InFlight, Issued, Lapsed, OnApproval,
  OnRefusedConfirm, OnRefusedIssue, OnUncertainIssue, RefusedBy, WithAPerson,
  clean,
}
import canton_conformance/flow/expect
import canton_conformance/flow/notifier
import canton_conformance/flow/order.{
  Abandon, AskAgain, Retry, SaysIssued, SaysNeverIssued,
}
import canton_conformance/flow/outside
import canton_conformance/flow/payment
import canton_conformance/flow/switch
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import canton_conformance/support/origin
import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(the_policy_approves_and_the_order_is_issued),
    scenario.of(a_person_approves_above_the_policy),
    scenario.of(a_person_approves_through_a_model_outage),
    scenario.of(a_refusal_before_the_verdict_ends_the_order_refused),
    scenario.of(two_orders_racing_for_the_last_credit),
    scenario.of(two_orders_racing_leave_the_numbers_gapless),
    scenario.of(a_start_that_asks_for_nothing_is_refused),
    scenario.of(a_person_declines_and_every_hold_is_released),
    scenario.of(a_hold_expiring_during_the_persons_wait_lapses_the_verdict),
    scenario.of(a_receiver_down_past_a_deadline_lapses_the_decision),
    scenario.of(a_hold_ended_before_the_policy_approves_lapses_the_decision),
    scenario.of(a_limit_lowered_mid_order_lapses_the_decision),
    scenario.of(a_confirm_refused_after_approval_is_retried_by_a_person),
    scenario.of(a_confirm_refused_after_approval_is_abandoned_by_a_person),
    scenario.of(the_same_word_at_two_waits_is_two_answers),
    scenario.of(the_number_stays_held_while_its_order_lives),
    scenario.of(an_uncertain_issue_is_asked_again_under_its_key),
    scenario.of(an_uncertain_issue_asked_again_by_a_person_is_issued_once),
    scenario.of(an_uncertain_issue_recorded_issued_ends_issued),
    scenario.of(an_uncertain_issue_recorded_never_issued_is_abandoned),
    scenario.of(an_abandon_while_the_issue_is_uncertain_is_refused),
    scenario.of(a_refused_issue_is_abandoned_by_a_person),
    scenario.of(a_refused_issue_retried_by_a_person_is_issued),
    scenario.of(notify_down_for_long_never_undoes_the_order),
  ]
}

fn limited(s: App, limit: Int) -> Nil {
  assert app.set_limit(s, "cu", limit) == Applied(Nil)
  Nil
}

fn hold_runs_out() {
  duration.minutes(app.hold_minutes + 1)
}

// Issued.

/// The model recommends, the policy proceeds; the number, the credit and
/// the charge are confirmed, the issuer authorizes once, and the fact is
/// heard by the books, the customer's notice and the points, each once.
fn the_policy_approves_and_the_order_is_issued(rig: Rig) {
  let s = app.new(rig)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 35) == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 35
  assert app.charged(s, "cu") == 35
  assert app.credit(s, "cu") == Credit(100, 35, 65)
  assert app.notice_of(s, "i1") == notifier.Told(1)
  assert app.points_of(s, "cu") == 3
  assert app.authorizations(s, "i1") == 1
  assert app.next_number(s) == 2
  clean(s)
}

/// Above the policy's limit a person decides; the holds wait with them.
fn a_person_approves_above_the_policy(rig: Rig) {
  let s = app.new(rig)
  limited(s, 500)
  assert app.open(s, "i1", "cu", 150) == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == WithAPerson(OnApproval, "review: over 100")
  assert app.credit(s, "cu").available == 350
  assert app.approve(s, "i1") == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 150
  clean(s)
}

/// The model does not answer: a person decides with nothing recommended;
/// approving the recommendation is refused, approving anyway issues.
fn a_person_approves_through_a_model_outage(rig: Rig) {
  let s = app.new(rig)
  outside.model_up(s.tag, False)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  app.settle(s)
  let assert WithAPerson(OnApproval, "no recommendation" <> _) =
    app.act(s, "i1")
  let assert Refused(order.NothingRecommended) = app.approve(s, "i1")
  assert app.approve_anyway(s, "i1") == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 30
  clean(s)
}

// Refused before the verdict.

/// A part refuses before the verdict: the order ends refused, naming it,
/// and what was held is given back.
fn a_refusal_before_the_verdict_ends_the_order_refused(rig: Rig) {
  let s = app.new(rig)
  limited(s, 20)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  app.settle(s)
  let refused =
    RefusedBy("credit", "not enough credit: 20 available, 30 wanted")
  assert app.act(s, "i1") == refused
  assert app.next_number(s) == 1
  assert app.charged(s, "cu") == 0
  assert app.credit(s, "cu").available == 20
  // A decline after the order ended is refused and changes nothing: no
  // verdict is recorded.
  assert app.decline(s, "i1", "late") == Refused(order.NotNow)
  assert app.decision(s, "i1") == Error("no such occurrence")
  assert app.act(s, "i1") == refused
  clean(s)
}

/// Two orders for the last of a customer's credit: one is issued, the
/// other refused by credit; the credit is never promised twice.
fn two_orders_racing_for_the_last_credit(rig: Rig) {
  let s = app.new(rig)
  limited(s, 50)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  assert app.open(s, "i2", "cu", 30) == canton.Owed
  app.settle(s)
  let acts = [app.act(s, "i1"), app.act(s, "i2")]
  assert list.count(acts, fn(a) {
      case a {
        Issued(_) -> True
        _ -> False
      }
    })
    == 1
  assert list.count(acts, fn(a) {
      case a {
        RefusedBy("credit", _) -> True
        _ -> False
      }
    })
    == 1
  assert app.posted(s, "cu") == 30
  assert app.credit(s, "cu").available == 20
  clean(s)
}

/// The same race, read as the reference reads it: the order issued holds
/// number 1, and the next number is 2. Both orders take a number before
/// either hears credit, so the one refused gives back the number it took;
/// which number the issued one holds is the order the takes ran in.
fn two_orders_racing_leave_the_numbers_gapless(rig: Rig) {
  let s = app.new(rig)
  limited(s, 50)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  assert app.open(s, "i2", "cu", 30) == canton.Owed
  app.settle(s)
  let assert [Issued(n)] =
    list.filter([app.act(s, "i1"), app.act(s, "i2")], fn(a) {
      case a {
        Issued(_) -> True
        _ -> False
      }
    })
  // The gap the refused order left is the next number taken.
  assert app.next_number(s) == 3 - n
}

/// A start that asks for nothing is refused at the door: an amount of
/// nothing, a person's wait of no time.
fn a_start_that_asks_for_nothing_is_refused(rig: Rig) {
  let s = app.new(rig)
  limited(s, 100)
  let assert Refused(order.BadInput("the input does not read: " <> _)) =
    app.open(s, "i1", "cu", 0)
  let assert Refused(order.BadInput("the input does not read: " <> _)) =
    app.open_with(s, "i2", "A", "cu", 30, 0)
  app.settle(s)
  assert app.next_number(s) == 1
  clean(s)
}

// Declined.

/// A person declines: every hold is released, nothing is charged, the
/// number goes to the next order.
fn a_person_declines_and_every_hold_is_released(rig: Rig) {
  let s = app.new(rig)
  limited(s, 500)
  assert app.open(s, "i1", "cu", 150) == canton.Owed
  app.settle(s)
  assert app.decline(s, "i1", "wrong customer") == Applied(Nil)
  app.settle(s)
  assert app.act(s, "i1") == Declined("ana", "wrong customer")
  assert app.credit(s, "cu").available == 500
  assert app.charged(s, "cu") == 0
  assert app.next_number(s) == 1
  clean(s)
}

// A lapse before the verdict.

fn lapsed_and_released(s: App, limit: Int) -> Nil {
  let assert Lapsed(_) = app.act(s, "i1")
  assert app.charged(s, "cu") == 0
  assert app.credit(s, "cu").available == limit
  assert app.next_number(s) == 1
  clean(s)
}

/// The holds run out while a person decides: the verdict lapses, recorded;
/// a verdict after it changes nothing.
fn a_hold_expiring_during_the_persons_wait_lapses_the_verdict(rig: Rig) {
  let s = app.new(rig)
  limited(s, 500)
  assert app.open(s, "i1", "cu", 150) == canton.Owed
  app.settle(s)
  let assert WithAPerson(OnApproval, _) = app.act(s, "i1")
  app.wait(s, hold_runs_out())
  assert app.act(s, "i1") == Lapsed("a hold expired")
  assert app.decision(s, "i1") == Ok("expired")
  let _ = app.approve(s, "i1")
  app.settle(s)
  lapsed_and_released(s, 500)
}

/// Credit does not answer while the other holds run out, and a person was
/// to decide: the decision lapses before anyone is asked, without waiting
/// for credit, and the hold credit places once it is back is let go.
fn a_receiver_down_past_a_deadline_lapses_the_decision(rig: Rig) {
  let s = app.new(rig)
  limited(s, 500)
  switch.set(s.tag, "credit", "cu", switch.Down)
  assert app.open(s, "i1", "cu", 150) == canton.Owed
  app.settle(s)
  app.wait(s, hold_runs_out())
  assert app.act(s, "i1") == Lapsed("a hold expired")
  switch.set(s.tag, "credit", "cu", switch.Up)
  app.wait(s, duration.minutes(1))
  app.wait(s, duration.minutes(1))
  assert app.decision(s, "i1") == Error("no such occurrence")
  lapsed_and_released(s, 500)
}

/// The same under the policy's limit: the policy would approve, but a hold
/// already ended, so the decision lapses; never a confirm refused.
fn a_hold_ended_before_the_policy_approves_lapses_the_decision(rig: Rig) {
  let s = app.new(rig)
  limited(s, 100)
  switch.set(s.tag, "credit", "cu", switch.Down)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  app.settle(s)
  app.wait(s, hold_runs_out())
  switch.set(s.tag, "credit", "cu", switch.Up)
  app.wait(s, duration.minutes(1))
  app.wait(s, duration.minutes(1))
  lapsed_and_released(s, 100)
}

/// The limit is lowered while a person decides: credit takes its hold
/// back, and the decision lapses, naming why.
fn a_limit_lowered_mid_order_lapses_the_decision(rig: Rig) {
  let s = app.new(rig)
  limited(s, 500)
  assert app.open(s, "i1", "cu", 150) == canton.Owed
  app.settle(s)
  assert app.set_limit(s, "cu", 100) == Applied(Nil)
  app.settle(s)
  let assert Lapsed(why) = app.act(s, "i1")
  assert string.contains(why, "limit lowered")
  assert app.charged(s, "cu") == 0
  assert app.next_number(s) == 1
  clean(s)
}

// A confirm refused after approval.

/// A person approves; while credit is down its confirm waits, and the
/// customer's method is declined and honoured again: the charge's hold was
/// taken back after the verdict, so its confirm is refused and goes to a
/// person.
fn refused_after_the_verdict(rig: Rig) -> App {
  let s = app.new(rig)
  limited(s, 500)
  assert app.open(s, "i1", "cu", 150) == canton.Owed
  app.settle(s)
  let assert WithAPerson(OnApproval, _) = app.act(s, "i1")
  switch.set(s.tag, "credit", "cu", switch.Down)
  assert app.approve(s, "i1") == canton.Owed
  app.settle(s)
  let assert Applied(Nil) = app.decline_method(s, "cu")
  let assert Applied(Nil) = honour(s)
  app.settle(s)
  switch.set(s.tag, "credit", "cu", switch.Up)
  app.wait(s, duration.minutes(1))
  let assert WithAPerson(OnRefusedConfirm, "the payment confirm refused" <> _) =
    app.act(s, "i1")
  s
}

fn honour(s: App) {
  system.send(
    s.payment,
    contract.id("honour" <> int.to_string(expect.unique())),
    origin.a_test(),
    payment.HonourMethod("cu"),
  )
}

/// Never undone silently: the person retries, and the charge is held and
/// confirmed anew.
fn a_confirm_refused_after_approval_is_retried_by_a_person(rig: Rig) {
  let s = refused_after_the_verdict(rig)
  assert app.credit(s, "cu").used == 150
  let assert Ok(wait) = app.wait_of(s, "i1")
  assert app.resolve(s, "i1", wait, Retry("ana")) == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 150
  assert app.charged(s, "cu") == 150
  clean(s)
}

/// The person gives the order up: what was confirmed is given back by
/// their word, what was held is released, the number is free.
fn a_confirm_refused_after_approval_is_abandoned_by_a_person(rig: Rig) {
  let s = refused_after_the_verdict(rig)
  let assert Ok(wait) = app.wait_of(s, "i1")
  assert app.resolve(s, "i1", wait, Abandon("ana", "card gone")) == Applied(Nil)
  app.settle(s)
  assert app.act(s, "i1") == Abandoned("ana", "card gone")
  assert app.credit(s, "cu").used == 0
  assert app.charged(s, "cu") == 0
  assert app.posted(s, "cu") == 0
  assert app.next_number(s) == 1
  clean(s)
}

/// A person's word answers one wait: "retry" at the first wait and again
/// at the second is two answers; the first said again is a duplicate.
fn the_same_word_at_two_waits_is_two_answers(rig: Rig) {
  let s = refused_after_the_verdict(rig)
  let assert Applied(Nil) = app.decline_method(s, "cu")
  assert app.wait_of(s, "i1") == Ok(1)
  assert app.resolve(s, "i1", 1, Retry("ana")) == canton.Owed
  app.settle(s)
  let assert WithAPerson(OnRefusedConfirm, "payment's hold, again refused" <> _) =
    app.act(s, "i1")
  assert app.resolve(s, "i1", 1, Retry("ana")) == canton.Owed
  app.settle(s)
  let assert WithAPerson(OnRefusedConfirm, "payment's hold, again refused" <> _) =
    app.act(s, "i1")
  let assert Applied(Nil) = honour(s)
  assert app.wait_of(s, "i1") == Ok(2)
  assert app.resolve(s, "i1", 2, Retry("ana")) == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.charged(s, "cu") == 150
  clean(s)
}

/// The number stays held while its order lives: credit is down long after
/// a person approved, and the holds run out; only the credit's and the
/// charge's confirms go to a person, never the number's.
fn the_number_stays_held_while_its_order_lives(rig: Rig) {
  let s = app.new(rig)
  limited(s, 500)
  assert app.open(s, "i1", "cu", 150) == canton.Owed
  app.settle(s)
  switch.set(s.tag, "credit", "cu", switch.Down)
  assert app.approve(s, "i1") == canton.Owed
  app.settle(s)
  // The holds run out while credit is down: the charge's expiry fires,
  // the credit's waits with its confirm.
  app.wait(s, hold_runs_out())
  switch.set(s.tag, "credit", "cu", switch.Up)
  // Past the pauses of what credit failed while down, its expiry runs
  // before its confirm, as the reference ends every hold first: performed
  // by hand, in that order.
  memory.advance(s.clock, duration.minutes(1))
  expire_first(s)
  let waited = retry_each(s, 4)
  assert list.length(waited) == 2
  assert !list.any(waited, string.contains(_, "numbers"))
  assert app.act(s, "i1") == Issued(1)
  assert app.charged(s, "cu") == 150
  assert app.posted(s, "cu") == 150
  clean(s)
}

fn expire_first(s: App) -> Nil {
  let assert Ok(work) = system.pending(s.system, at_most: 1000)
  list.each(work, fn(one) {
    case one {
      work.Fire(..) -> {
        let _ = system.perform(s.system, one)
        Nil
      }
      _ -> Nil
    }
  })
  app.settle(s)
  Nil
}

fn retry_each(s: App, left: Int) -> List(String) {
  case left, app.wait_of(s, "i1") {
    0, _ | _, Error(Nil) -> []
    _, Ok(wait) -> {
      let assert WithAPerson(OnRefusedConfirm, why) = app.act(s, "i1")
      assert app.resolve(s, "i1", wait, Retry("ana")) == canton.Owed
      app.settle(s)
      [why, ..retry_each(s, left - 1)]
    }
  }
}

// The outside issue: the commitment.

/// The issuer authorizes and its answer is lost: the order asks again
/// under the same key and hears the one authorization; issued once.
fn an_uncertain_issue_is_asked_again_under_its_key(rig: Rig) {
  let s = app.new(rig)
  outside.issuer_mode(s.tag, outside.AnswerLost)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == InFlight("sleeping")
  outside.issuer_mode(s.tag, outside.Authorizes)
  app.wait(s, duration.seconds(2))
  assert app.act(s, "i1") == Issued(1)
  assert app.authorizations(s, "i1") == 1
  assert app.posted(s, "cu") == 30
  clean(s)
}

/// The issue stays uncertain past its tries: a person, everything
/// confirmed, nothing given back.
fn uncertain_with_a_person(rig: Rig, mode: outside.Mode) -> App {
  let s = app.new(rig)
  outside.issuer_mode(s.tag, mode)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  app.settle(s)
  app.wait(s, duration.seconds(2))
  app.wait(s, duration.seconds(4))
  app.wait(s, duration.seconds(8))
  let assert WithAPerson(OnUncertainIssue, " after 4 tries: " <> _) =
    app.act(s, "i1")
  assert app.charged(s, "cu") == 30
  s
}

/// The person asks again: under the same key, never a second order.
fn an_uncertain_issue_asked_again_by_a_person_is_issued_once(rig: Rig) {
  let s = uncertain_with_a_person(rig, outside.AnswerLost)
  outside.issuer_mode(s.tag, outside.Authorizes)
  let assert Ok(wait) = app.wait_of(s, "i1")
  assert app.answer_issue(s, "i1", wait, AskAgain("ana")) == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.authorizations(s, "i1") == 1
  assert app.posted(s, "cu") == 30
  clean(s)
}

/// The person reads at the issuer that it issued, and records it: issued,
/// and the fact goes out.
fn an_uncertain_issue_recorded_issued_ends_issued(rig: Rig) {
  let s = uncertain_with_a_person(rig, outside.AnswerLost)
  let assert Ok(wait) = app.wait_of(s, "i1")
  assert app.answer_issue(s, "i1", wait, SaysIssued("ana")) == Applied(Nil)
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.authorizations(s, "i1") == 1
  assert app.posted(s, "cu") == 30
  clean(s)
}

/// The issuer never issued it; recorded so, and only then the order is
/// abandoned: credit restored, charge refunded, number voided.
fn an_uncertain_issue_recorded_never_issued_is_abandoned(rig: Rig) {
  let s = uncertain_with_a_person(rig, outside.Silent)
  let assert Ok(wait) = app.wait_of(s, "i1")
  assert app.answer_issue(
      s,
      "i1",
      wait,
      SaysNeverIssued("ana", "no such order at the issuer"),
    )
    == Applied(Nil)
  app.settle(s)
  assert app.act(s, "i1")
    == Abandoned(
      "ana",
      "the issuer never issued it: no such order at the issuer",
    )
  assert app.charged(s, "cu") == 0
  assert app.credit(s, "cu").used == 0
  assert app.posted(s, "cu") == 0
  assert app.authorizations(s, "i1") == 0
  assert app.next_number(s) == 2
  clean(s)
}

/// An uncertain issue may have happened: an abandon is refused while it
/// is uncertain, and the order still waits with nothing given back.
fn an_abandon_while_the_issue_is_uncertain_is_refused(rig: Rig) {
  let s = uncertain_with_a_person(rig, outside.AnswerLost)
  let assert Refused(order.IssueMayHaveHappened) =
    app.resolve(s, "i1", 1, Abandon("ana", "stuck"))
  app.settle(s)
  let assert WithAPerson(OnUncertainIssue, _) = app.act(s, "i1")
  assert app.charged(s, "cu") == 30
  assert app.credit(s, "cu").used == 30
}

/// The issuer refuses after every confirm: a person gives the order up;
/// the number, used, is voided, never given to another order.
fn a_refused_issue_is_abandoned_by_a_person(rig: Rig) {
  let s = app.new(rig)
  outside.issuer_mode(s.tag, outside.Refuses)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  app.settle(s)
  let assert WithAPerson(OnRefusedIssue, _) = app.act(s, "i1")
  assert app.charged(s, "cu") == 30
  let assert Ok(wait) = app.wait_of(s, "i1")
  assert app.resolve(s, "i1", wait, Abandon("ana", "not issuable"))
    == Applied(Nil)
  app.settle(s)
  assert app.act(s, "i1") == Abandoned("ana", "not issuable")
  assert app.charged(s, "cu") == 0
  assert app.posted(s, "cu") == 0
  assert app.credit(s, "cu").used == 0
  assert app.authorizations(s, "i1") == 0
  assert app.next_number(s) == 2
  clean(s)
}

/// The issuer refuses, then a person retries once it would authorize: a
/// new request (a refusal is certain), issued.
fn a_refused_issue_retried_by_a_person_is_issued(rig: Rig) {
  let s = app.new(rig)
  outside.issuer_mode(s.tag, outside.Refuses)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  app.settle(s)
  outside.issuer_mode(s.tag, outside.Authorizes)
  let assert Ok(wait) = app.wait_of(s, "i1")
  assert app.resolve(s, "i1", wait, Retry("ana")) == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.authorizations(s, "i1") == 1
  assert app.posted(s, "cu") == 30
  clean(s)
}

// After the commitment.

/// The provider that tells customers is down for long: the order stays
/// issued and posted; the notice tries, then waits with a person, whose
/// word tells the customer once the provider is back.
fn notify_down_for_long_never_undoes_the_order(rig: Rig) {
  let s = app.new(rig)
  outside.provider_up(s.tag, False)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  app.settle(s)
  app.wait(s, duration.seconds(1))
  app.wait(s, duration.seconds(2))
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 30
  let assert notifier.WithPerson(
    why: "the customer not told after 3 tries: the provider does not answer",
    ..,
  ) = app.notice_of(s, "i1")
  outside.provider_up(s.tag, True)
  // The notifier waits again to tell: owed until it rests.
  let assert canton.Owed =
    system.send(
      s.notifier,
      contract.id("resend"),
      origin.a_test(),
      notifier.Resend("i1", 1, "ana"),
    )
  app.settle(s)
  assert app.notice_of(s, "i1") == notifier.Told(4)
  clean(s)
}
