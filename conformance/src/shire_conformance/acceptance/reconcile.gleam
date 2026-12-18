//// The reconciliation catches each violation written into a state machine's
//// state, its lines or timers, or the outside issuer, as a bug or a lost
//// message would leave it.

import gleam/dict
import gleam/list
import gleam/string
import gleam/time/duration
import shire.{Applied}
import shire/backend
import shire/contract
import shire/system.{type Violation}
import shire_conformance/flow/app.{type App, clean}
import shire_conformance/flow/credit
import shire_conformance/flow/expect
import shire_conformance/flow/invariants
import shire_conformance/flow/ledger
import shire_conformance/flow/numbers
import shire_conformance/flow/order
import shire_conformance/flow/outside
import shire_conformance/flow/payment
import shire_conformance/flow/switch
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(books_other_than_the_charge_are_caught),
    scenario.of(credit_used_other_than_its_holds_is_caught),
    scenario.of(a_number_not_its_holds_is_caught),
    scenario.of(a_hold_outliving_its_order_is_caught),
    scenario.of(a_second_authorization_outside_is_caught),
    scenario.of(an_order_waiting_with_no_deadline_is_caught),
    scenario.of(an_order_issued_by_no_order_is_caught),
    scenario.of(a_line_to_a_state_machine_nobody_runs_is_caught),
    scenario.of(a_fact_of_an_undeclared_kind_is_caught),
    scenario.of(an_order_within_its_grace_is_not_judged),
  ]
}

/// One order of 30 issued, posted, told; the reconciliation clean.
fn one_issued(rig: Rig) -> App {
  let s = app.new(rig)
  assert app.set_limit(s, "cu", 100) == Applied(Nil)
  assert app.open(s, "i1", "cu", 30) == shire.Owed
  app.settle(s)
  clean(s)
  s
}

fn broken(s: App, grace: duration.Duration) -> List(Violation) {
  let scope = app.scope(s)
  let assert Ok(report) =
    system.reconcile(s.system, grace, invariants.all(scope, settled: True))
  report.violations
}

/// Whether an invariant named `name` is broken, saying `detail`.
fn catches(s: App, name: String, detail: String) -> Bool {
  list.any(broken(s, duration.seconds(0)), fn(violation) {
    case violation {
      system.Broken(invariant, said) ->
        invariant == name && string.contains(said, detail)
      _ -> False
    }
  })
}

fn books_other_than_the_charge_are_caught(rig: Rig) {
  let s = one_issued(rig)
  switch.tamper(s.tag, "ledger", "cu", fn(books: ledger.State) {
    ledger.Books(dict.insert(books.posted, "i1", 40))
  })
  assert catches(s, "posted is charged is credit used", "posted 40")
}

/// Credit used is the sum of its holds by construction: a hold's amount
/// changed behind the rules' back is what drifts, and it is caught as
/// credit used other than what was charged.
fn credit_used_other_than_its_holds_is_caught(rig: Rig) {
  let s = one_issued(rig)
  switch.tamper(s.tag, "credit", "cu", fn(line: credit.State) {
    credit.State(
      ..line,
      holds: list.map(line.holds, fn(hold) { credit.Hold(..hold, amount: 25) }),
    )
  })
  assert catches(s, "posted is charged is credit used", "credit used 25")
}

fn a_number_not_its_holds_is_caught(rig: Rig) {
  let s = one_issued(rig)
  switch.tamper(s.tag, "numbers", "A", fn(taken: numbers.State) {
    let assert Ok(entry) = dict.get(taken.taken, 1)
    numbers.State(dict.delete(taken.taken, 1) |> dict.insert(2, entry))
  })
  assert catches(s, "an issued number is its hold's", "i1 issued number 1")
  assert catches(s, "a number is used once or released", "number 2 used by i1")
}

fn a_hold_outliving_its_order_is_caught(rig: Rig) {
  let s = one_issued(rig)
  switch.tamper(s.tag, "payment", "cu", fn(method: payment.State) {
    payment.State(
      ..method,
      charges: list.map(method.charges, fn(charge) {
        payment.Charge(..charge, status: payment.Held)
      }),
    )
  })
  assert catches(
    s,
    "every order holds its money where its outcome says",
    "a hold outlives its act",
  )
}

fn a_second_authorization_outside_is_caught(rig: Rig) {
  let s = one_issued(rig)
  let assert Ok(issue) = dict.get(outside.authorizations(s.tag), "i1#1")
  outside.authorize_again(s.tag, issue)
  assert catches(
    s,
    "issue authorizations are one per order issued",
    "i1 authorized 2 times",
  )
}

/// A run that owes an answer with its deadline disarmed behind the rules'
/// back: with nothing armed it rests, and nothing answers what it owes.
fn an_order_waiting_with_no_deadline_is_caught(rig: Rig) {
  let s = app.new(rig)
  assert app.set_limit(s, "cu", 500) == Applied(Nil)
  assert app.open(s, "i1", "cu", 150) == shire.Owed
  app.settle(s)
  let late = order.timers().encode(order.Late("person"))
  app.inject(s, order.name(), "i1", "lost", [], [backend.Disarm(late)])
  assert list.any(broken(s, duration.minutes(1)), fn(violation) {
    case violation {
      system.Broken("a run that owes an answer has a deadline armed", detail) ->
        string.starts_with(detail, "i1 owes")
      _ -> False
    }
  })
}

/// A fact "issued" no order wrote: the books post it, nothing was
/// charged, and the customer's books no longer add up.
fn an_order_issued_by_no_order_is_caught(rig: Rig) {
  let s = one_issued(rig)
  app.say_issued(s, "bogus", order.IssuedFact("bogus", "A", "cu2", 7, 30))
  app.settle(s)
  assert catches(s, "posted is charged is credit used", "cu2: posted is not")
}

/// A line addressed to a state machine no system runs.
fn a_line_to_a_state_machine_nobody_runs_is_caught(rig: Rig) {
  let s = app.new(rig)
  let tell =
    backend.Tell(
      to: contract.name("nobody"),
      partition: contract.partition("x"),
      body: "anything",
    )
  app.inject(s, order.name(), "i1", "to-nobody", [tell], [])
  app.settle(s)
  let assert [system.NobodyReads(system.TellUnread(..))] =
    broken(s, duration.seconds(0))
}

/// A fact of a kind its state machine never declared it announces. Shire has
/// no declaration of what a state machine announces, only of what it hears: a
/// fact nobody hears is no violation. Cannot be expressed: pending.
fn a_fact_of_an_undeclared_kind_is_caught(rig: Rig) {
  let s = app.new(rig)
  let fact = backend.Fact(of: ledger.name(), kind: "refunded", body: "anything")
  app.inject(s, ledger.name(), "cu", "undeclared", [fact], [])
  app.settle(s)
  assert broken(s, duration.seconds(0)) == []
  expect_pending_violation(s)
}

fn expect_pending_violation(s: App) -> Nil {
  expect.pending(
    "shire has no declaration of the facts a state machine says",
    fn() {
      let assert [_] = broken(s, duration.seconds(0))
    },
  )
}

/// An order that said something within the grace may not have been heard
/// yet: not judged; past it, the same state is a violation. Shire's grace
/// covers its own bookkeeping (lines, timers), not the application's
/// invariants, which are judged at once: pending.
fn an_order_within_its_grace_is_not_judged(rig: Rig) {
  let s = one_issued(rig)
  switch.tamper(s.tag, "ledger", "cu", fn(books: ledger.State) {
    ledger.Books(dict.insert(books.posted, "i1", 40))
  })
  expect.pending("an invariant has no grace", fn() {
    assert !list.any(broken(s, duration.minutes(1)), fn(v) {
      case v {
        system.Broken(..) -> True
        _ -> False
      }
    })
  })
  assert catches(s, "posted is charged is credit used", "posted 40")
}
