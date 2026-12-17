//// Workflows run as contexts on each backend, stepped by hand with
//// the manual clock: an approval that calls an outside model and then
//// waits on a person, reminding them up to three times
//// (`support/approval`), and a checkout that asks the holds for a hold and
//// races the hold's expiry (`support/checkout`).
//// Then the same scenarios with the pending work performed in a seeded
//// random order, some of it twice, end as they do in order.

import canton.{Applied}
import canton/backend.{type Timer, Armed, Disarmed}
import canton/contract
import canton/memory
import canton/system.{type Context, type System, Settled, Stale}
import canton/work.{type Work, Deliver, Fire}
import canton/workflow.{type Run, Resting, Run, Waiting}
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import canton_conformance/support/approval
import canton_conformance/support/checkout
import canton_conformance/support/holds
import canton_conformance/support/listing
import canton_conformance/support/origin.{type Origin}
import canton_conformance/support/random.{type Random, Random, next, pick}
import canton_conformance/support/reads
import gleam/list
import gleam/time/duration.{type Duration}
import gleam/time/timestamp

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(an_approval_the_model_approves_rests_with_nothing_armed),
    scenario.of(the_models_deadline_hands_it_to_a_person_who_is_reminded),
    scenario.of(a_model_result_while_a_person_has_it_lets_the_deadline_run_on),
    scenario.of(after_three_reminders_it_rests_with_the_person),
    scenario.of(a_late_firing_of_a_wait_left_runs_nothing),
    scenario.of(a_late_firing_of_the_same_deadline_runs_nothing),
    scenario.of(the_orders_deadline_before_the_holds_expiry),
    scenario.of(the_holds_expiry_before_the_orders_deadline),
    scenario.of(a_paid_order_confirms_its_hold),
    scenario.of(a_run_shows_until_when_it_waits),
    scenario.of(a_refused_hold_rests_the_order_lost),
    scenario.of(the_scenarios_in_any_order_end_as_in_order),
  ]
}

type World {
  World(
    rig: Rig,
    system: System(Origin),
    backend: backend.Backend,
    clock: memory.Clock,
    approval: Context(
      Run(approval.State, approval.Timer),
      approval.Command,
      approval.Timer,
      Nil,
      approval.Refusal,
      Origin,
    ),
    checkout: Context(
      Run(checkout.State, checkout.Timer),
      checkout.Command,
      checkout.Timer,
      Nil,
      checkout.Refusal,
      Origin,
    ),
    holds: Context(
      holds.State,
      holds.Command,
      holds.Timer,
      holds.Answer,
      holds.Refusal,
      Origin,
    ),
  )
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, approval_handle) =
    system.plan(origins: origin.codec())
    |> system.add(approval.definition(rig.storage(rig, approval.initial())))
  let #(plan, checkout_handle) =
    system.add(plan, checkout.definition(rig.storage(rig, checkout.initial())))
  let #(plan, holds_handle) =
    system.add(
      plan,
      holds.definition(rig.storage(rig, fn(_) { holds.initial() })),
    )
  let plan = system.performs(plan, approval.model(), with: approval.model_says)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(approval) = system.get(started, approval_handle)
  let assert Ok(checkout) = system.get(started, checkout_handle)
  let assert Ok(holds) = system.get(started, holds_handle)
  World(rig, started, backend, clock, approval, checkout, holds)
}

fn hours(n: Int) -> Duration {
  duration.hours(n)
}

fn minutes(n: Int) -> Duration {
  duration.minutes(n)
}

fn open(world: World, id: String, subject: String) -> Nil {
  assert system.send(
      world.approval,
      contract.id("open-" <> id),
      origin.a_test(),
      approval.Open(id, subject),
    )
    == canton.Owed
  Nil
}

fn verdict(world: World, id: String, by: String, approve: Bool) -> Nil {
  assert system.send(
      world.approval,
      contract.id("verdict-" <> id),
      origin.a_test(),
      approval.Verdict(id, by, approve),
    )
    == Applied(Nil)
  Nil
}

fn an_approval(
  world: World,
  id: String,
) -> Run(approval.State, approval.Timer) {
  let assert Ok(run) = reads.state(world.approval, contract.partition(id))
  run
}

fn start(
  world: World,
  order: String,
  account: String,
  amount: Int,
  minutes: Int,
) -> Nil {
  assert system.send(
      world.holds,
      contract.id("limit-" <> account),
      origin.a_test(),
      holds.SetLimit(account, 10),
    )
    == Applied(holds.Done)
  assert system.send(
      world.checkout,
      contract.id("start-" <> order),
      origin.a_test(),
      checkout.Start(order, account, amount, minutes),
    )
    == canton.Owed
  Nil
}

fn pay(world: World, order: String) -> Nil {
  assert system.send(
      world.checkout,
      contract.id("pay-" <> order),
      origin.a_test(),
      checkout.Pay(order),
    )
    == Applied(Nil)
  Nil
}

fn an_order(
  world: World,
  order: String,
) -> Run(checkout.State, checkout.Timer) {
  let assert Ok(run) = reads.state(world.checkout, contract.partition(order))
  run
}

fn an_account(world: World, account: String) -> holds.State {
  let assert Ok(state) = reads.state(world.holds, contract.partition(account))
  state
}

/// The timer rows of a partition of a context.
fn timers(world: World, context: String, partition: String) -> List(Timer) {
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      context: contract.name(context),
      partition: contract.partition(partition),
    )
  snapshot.timers
}

/// The timer row of a signal, as its codec writes it.
fn timer(
  world: World,
  context: String,
  partition: String,
  signal: String,
) -> Timer {
  let assert Ok(row) =
    list.find(timers(world, context, partition), fn(row) {
      row.signal == signal
    })
  row
}

/// How many overdue facts the approval `id` announced.
fn overdue(world: World, id: String) -> Int {
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      context: contract.name("approval"),
      partition: contract.partition(id),
    )
  list.count(snapshot.lines, fn(one) {
    case { one.0 }.message {
      backend.Fact(kind: "overdue", ..) -> True
      _ -> False
    }
  })
}

fn is_fire(work: Work) -> Bool {
  case work {
    Fire(_) -> True
    _ -> False
  }
}

/// A call, or its result: a line its own context reads.
fn is_call(work: Work) -> Bool {
  case work {
    work.Call(_) -> True
    Deliver(reader, line) -> reader == line.of
    _ -> False
  }
}

/// Perform the pending work `which` keeps, until none is left.
fn perform_only(world: World, which: fn(Work) -> Bool) -> Nil {
  case list.find(listing.pending(world.system), which) {
    Error(Nil) -> Nil
    Ok(work) -> {
      assert listing.perform(world.system, work) == Settled
      perform_only(world, which)
    }
  }
}

fn later(world: World, by: Duration) -> Nil {
  memory.advance(world.clock, by:)
}

fn due(after: Duration) -> timestamp.Timestamp {
  timestamp.add(t0(), after)
}

/// A person has the approval `id` of `subject`, reminded `reminders`
/// times, until `until`.
fn with_person(
  id: String,
  subject: String,
  reminders: Int,
  until: Duration,
) -> Run(approval.State, approval.Timer) {
  Run(
    approval.WithPerson(id, subject, reminders, due(until)),
    Waiting(workflow.deadline(at: due(until), fires: approval.Overdue)),
  )
}

// The approval.

fn an_approval_the_model_approves_rests_with_nothing_armed(rig: Rig) {
  let world = world(rig)
  open(world, "a1", "fine")
  assert an_approval(world, "a1").standing
    == Waiting(workflow.deadline(
      at: due(approval.model_time()),
      fires: approval.ModelLate,
    ))
  assert timer(world, "approval", "a1", "model-late").status == Armed
  listing.settle(world.system)
  assert an_approval(world, "a1") == Run(approval.Approved("model"), Resting)
  assert reads.armed(world.approval, contract.partition("a1")) == Ok([])
  assert listing.parked(world.system) == []
}

fn the_models_deadline_hands_it_to_a_person_who_is_reminded(rig: Rig) {
  let world = world(rig)
  open(world, "a2", "slow")
  // The model does not answer in time.
  later(world, approval.model_time())
  perform_only(world, is_fire)
  let first = duration.add(approval.model_time(), hours(48))
  assert an_approval(world, "a2") == with_person("a2", "slow", 0, first)
  assert timer(world, "approval", "a2", "model-late").status != Armed
  // Each time the person lets it pass, it is announced, and the person
  // has two days more, from then.
  later(world, approval.person_time())
  perform_only(world, is_fire)
  later(world, approval.person_time())
  perform_only(world, is_fire)
  let third = duration.add(approval.model_time(), hours(144))
  assert an_approval(world, "a2") == with_person("a2", "slow", 2, third)
  assert overdue(world, "a2") == 2
  let row = timer(world, "approval", "a2", "overdue")
  assert row.status == Armed
  assert row.generation == 3
  assert row.due == due(third)
  // The person decides; the model's result comes after and changes nothing.
  verdict(world, "a2", "ana", True)
  assert an_approval(world, "a2") == Run(approval.Approved("ana"), Resting)
  assert timer(world, "approval", "a2", "overdue").status == Disarmed
  assert list.any(listing.pending(world.system), is_call)
  listing.settle(world.system)
  assert an_approval(world, "a2") == Run(approval.Approved("ana"), Resting)
  assert listing.parked(world.system) == []
}

fn a_model_result_while_a_person_has_it_lets_the_deadline_run_on(rig: Rig) {
  let world = world(rig)
  open(world, "a3", "slow")
  later(world, approval.model_time())
  perform_only(world, is_fire)
  let before = timer(world, "approval", "a3", "overdue")
  let waiting = an_approval(world, "a3")
  later(world, hours(1))
  perform_only(world, is_call)
  assert an_approval(world, "a3") == waiting
  assert timer(world, "approval", "a3", "overdue") == before
}

fn after_three_reminders_it_rests_with_the_person(rig: Rig) {
  let world = world(rig)
  open(world, "a4", "unsure")
  listing.settle(world.system)
  assert an_approval(world, "a4") == with_person("a4", "unsure", 0, hours(48))
  list.each([1, 2, 3], fn(_) {
    later(world, approval.person_time())
    perform_only(world, is_fire)
  })
  assert an_approval(world, "a4")
    == with_person("a4", "unsure", 3, hours(48 * 4))
  // The fourth time it rests with the person, reminded no more.
  later(world, approval.person_time())
  perform_only(world, is_fire)
  assert an_approval(world, "a4")
    == Run(approval.WithPerson("a4", "unsure", 3, due(hours(48 * 4))), Resting)
  assert reads.armed(world.approval, contract.partition("a4")) == Ok([])
  assert overdue(world, "a4") == 3
  // A person's verdict still settles it.
  verdict(world, "a4", "ana", False)
  assert an_approval(world, "a4") == Run(approval.Rejected("ana"), Resting)
  assert listing.parked(world.system) == []
}

fn a_late_firing_of_a_wait_left_runs_nothing(rig: Rig) {
  let world = world(rig)
  open(world, "a5", "slow")
  later(world, approval.model_time())
  // Both are due: the model's result and its deadline.
  let assert Ok(late) = list.find(listing.pending(world.system), is_fire)
  perform_only(world, is_call)
  let after = an_approval(world, "a5")
  let assert approval.WithPerson(reminders: 0, ..) = after.state
  assert listing.perform(world.system, late) == Stale
  assert an_approval(world, "a5") == after
}

// The checkout.

fn a_late_firing_of_the_same_deadline_runs_nothing(rig: Rig) {
  let world = world(rig)
  start(world, "o1", "acc1", 5, 20)
  later(world, minutes(5))
  // The first wait's deadline is due, and the hold's answer not delivered.
  let assert [late] = list.filter(listing.pending(world.system), is_fire)
  perform_only(world, fn(work) { !is_fire(work) })
  assert an_order(world, "o1")
    == Run(
      checkout.Held("o1", "acc1", 5),
      Waiting(workflow.deadline(at: due(minutes(25)), fires: checkout.GiveUp)),
    )
  let row = timer(world, "checkout", "o1", "give-up")
  assert row.status == Armed
  assert row.generation == 2
  assert row.due == due(minutes(25))
  // The wait entered names the same signal at another instant: the earlier
  // instance does not fire into it, even once the new one is due too.
  later(world, minutes(20))
  assert listing.perform(world.system, late) == Stale
  assert an_order(world, "o1").state == checkout.Held("o1", "acc1", 5)
  // The new one does.
  perform_only(world, is_fire)
  assert an_order(world, "o1") == Run(checkout.GaveUp, Resting)
}

fn the_orders_deadline_before_the_holds_expiry(rig: Rig) {
  let world = world(rig)
  start(world, "o2", "acc2", 5, 20)
  listing.settle(world.system)
  assert an_order(world, "o2").state == checkout.Held("o2", "acc2", 5)
  later(world, minutes(20))
  listing.settle(world.system)
  assert an_order(world, "o2") == Run(checkout.GaveUp, Resting)
  // The hold expires after: its fact reaches a resting run, which stays.
  later(world, minutes(10))
  listing.settle(world.system)
  assert an_order(world, "o2") == Run(checkout.GaveUp, Resting)
  assert holds.available(an_account(world, "acc2")) == 10
  assert listing.parked(world.system) == []
}

fn the_holds_expiry_before_the_orders_deadline(rig: Rig) {
  let world = world(rig)
  start(world, "o3", "acc3", 5, 40)
  listing.settle(world.system)
  later(world, minutes(30))
  listing.settle(world.system)
  assert an_order(world, "o3") == Run(checkout.Expired, Resting)
  assert timer(world, "checkout", "o3", "give-up").status == Disarmed
  later(world, minutes(10))
  assert listing.settle(world.system) == 0
  assert an_order(world, "o3") == Run(checkout.Expired, Resting)
  assert listing.parked(world.system) == []
}

fn a_paid_order_confirms_its_hold(rig: Rig) {
  let world = world(rig)
  start(world, "o4", "acc4", 5, 20)
  listing.settle(world.system)
  pay(world, "o4")
  listing.settle(world.system)
  assert an_order(world, "o4") == Run(checkout.Paid(5), Resting)
  later(world, hours(1))
  listing.settle(world.system)
  assert an_order(world, "o4") == Run(checkout.Paid(5), Resting)
  assert holds.available(an_account(world, "acc4")) == 5
  assert listing.parked(world.system) == []
}

fn a_run_shows_until_when_it_waits(rig: Rig) {
  let world = world(rig)
  start(world, "o5", "acc5", 5, 20)
  // Asked for its hold: it waits five minutes for the answer, as its run
  // and its timers say.
  assert an_order(world, "o5").standing
    == Waiting(workflow.deadline(at: due(minutes(5)), fires: checkout.GiveUp))
  assert reads.armed(world.checkout, contract.partition("o5"))
    == Ok([system.Armed(checkout.GiveUp, due(minutes(5)))])
  later(world, minutes(1))
  listing.settle(world.system)
  // Held: the same signal, due again for the payment.
  assert reads.armed(world.checkout, contract.partition("o5"))
    == Ok([system.Armed(checkout.GiveUp, due(minutes(21)))])
  // The hold it took lapses on its own deadline, in the holds.
  assert reads.armed(world.holds, contract.partition("acc5"))
    == Ok([system.Armed(holds.Lapse("o5"), due(minutes(31)))])
  pay(world, "o5")
  listing.settle(world.system)
  // Resting: nothing is armed, though the disarmed timer is still a row.
  assert reads.armed(world.checkout, contract.partition("o5")) == Ok([])
  assert reads.armed(world.holds, contract.partition("acc5")) == Ok([])
  assert reads.armed(world.checkout, contract.partition("none")) == Ok([])
}

fn a_refused_hold_rests_the_order_lost(rig: Rig) {
  let world = world(rig)
  start(world, "o5", "acc5", 50, 20)
  listing.settle(world.system)
  assert an_order(world, "o5")
    == Run(checkout.Lost(holds.OverLimit(10)), Resting)
  assert timer(world, "checkout", "o5", "give-up").status == Disarmed
}

// In a random order.

/// One step of a scenario: something sent, or the clock moved. The work
/// pending is performed after each.
type Step {
  Do(fn(World) -> Nil)
  Later(Duration)
}

fn scenario() -> List(Step) {
  [
    Do(fn(world) {
      open(world, "a1", "fine")
      open(world, "a2", "slow")
      open(world, "a3", "unsure")
      start(world, "o1", "acc1", 5, 20)
      start(world, "o2", "acc2", 5, 40)
      start(world, "o3", "acc3", 5, 20)
      start(world, "o4", "acc4", 50, 20)
    }),
    Do(fn(world) { pay(world, "o3") }),
    Later(minutes(20)),
    Later(minutes(10)),
    Later(minutes(10)),
    Later(hours(48)),
    Do(fn(world) { verdict(world, "a2", "ana", True) }),
    Later(hours(48)),
  ]
}

/// The final states of every partition the scenario touches.
fn outcome(world: World) {
  #(
    list.map(["a1", "a2", "a3"], an_approval(world, _)),
    list.map(["o1", "o2", "o3", "o4"], an_order(world, _)),
    list.map(["acc1", "acc2", "acc3", "acc4"], an_account(world, _)),
    listing.parked(world.system),
  )
}

fn run(rig: Rig, steps: List(Step), drain: fn(World, r) -> r, with: r) {
  let world = world(rig)
  let with = drain(world, with)
  list.fold(steps, with, fn(with, step) {
    case step {
      Do(act) -> act(world)
      Later(by) -> later(world, by)
    }
    drain(world, with)
  })
  outcome(world)
}

/// Perform pending work in a random order, some of it twice, until none is
/// left.
fn shuffled(world: World, random: Random) -> Random {
  case listing.pending(world.system) {
    [] -> random
    pending -> {
      let #(work, random) = pick(random, pending)
      let _ = listing.perform(world.system, work)
      let #(again, random) = next(random, 3)
      let _ = case again {
        0 -> listing.perform(world.system, work)
        _ -> Stale
      }
      shuffled(world, random)
    }
  }
}

fn in_order(world: World, _: Nil) -> Nil {
  listing.settle(world.system)
  Nil
}

fn the_scenarios_in_any_order_end_as_in_order(rig: Rig) {
  let in_order = run(rig, scenario(), in_order, Nil)
  assert in_order.0
    == [
      Run(approval.Approved("model"), Resting),
      Run(approval.Approved("ana"), Resting),
      with_person("a3", "unsure", 2, duration.add(minutes(40), hours(144))),
    ]
  assert in_order.1
    == [
      Run(checkout.GaveUp, Resting),
      Run(checkout.Expired, Resting),
      Run(checkout.Paid(5), Resting),
      Run(checkout.Lost(holds.OverLimit(10)), Resting),
    ]
  assert in_order.3 == []
  list.each(random.numbers(1, 20), fn(seed) {
    assert run(rig, scenario(), shuffled, Random(seed)) == in_order
  })
}
