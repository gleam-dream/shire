//// Workflows run as contexts on each backend, stepped by hand with
//// the manual clock: an approval that calls an outside model and then
//// waits on a person (`support/approval`), and a checkout that asks the
//// holds for a hold and races the hold's expiry (`support/checkout`).
//// Then the same scenarios with the pending work performed in a seeded
//// random order, some of it twice, end as they do in order.

import canton.{Applied}
import canton/backend.{type Timer, Armed, Disarmed}
import canton/contract
import canton/memory
import canton/system.{type Context, type System, Settled, Stale}
import canton/work.{type Work, Fire, Perform}
import canton/workflow.{type Run, Ended, Run, Waiting}
import gleam/list
import gleam/time/duration.{type Duration}
import gleam/time/timestamp
import support/approval
import support/checkout
import support/holds
import support/listing
import support/origin.{type Origin}
import support/random.{type Random, Random, next, pick}
import support/rig.{type Rig}

type World {
  World(
    rig: Rig,
    system: System(Origin),
    backend: backend.Backend,
    clock: memory.Clock,
    approval: Context(
      Run(approval.State, approval.Command),
      approval.Command,
      Nil,
      approval.Refusal,
      Origin,
    ),
    checkout: Context(
      Run(checkout.State, checkout.Command),
      checkout.Command,
      Nil,
      checkout.Refusal,
      Origin,
    ),
    holds: Context(
      holds.State,
      holds.Command,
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
    system.system(origins: origin.codec())
    |> system.add(
      approval.definition(rig.storage(
        rig,
        approval.initial(),
        workflow.decider(approval.flow()),
      )),
    )
  let #(plan, checkout_handle) =
    system.add(
      plan,
      checkout.definition(rig.storage(
        rig,
        checkout.initial(),
        workflow.decider(checkout.flow()),
      )),
    )
  let #(plan, holds_handle) =
    system.add(
      plan,
      holds.definition(rig.storage(rig, holds.initial(), holds.decider())),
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
    == Applied(Nil)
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
) -> Run(approval.State, approval.Command) {
  let assert Ok(run) = system.read(world.approval, contract.partition(id))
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
    == Applied(Nil)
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
) -> Run(checkout.State, checkout.Command) {
  let assert Ok(run) = system.read(world.checkout, contract.partition(order))
  run
}

fn an_account(world: World, account: String) -> holds.State {
  let assert Ok(state) = system.read(world.holds, contract.partition(account))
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

/// The timer row of a command, as its codec writes it.
fn timer(
  world: World,
  context: String,
  partition: String,
  command: String,
) -> Timer {
  let assert Ok(row) =
    list.find(timers(world, context, partition), fn(row) {
      row.command == command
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
  list.count(snapshot.lines, fn(line) {
    case line.message {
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

fn is_call(work: Work) -> Bool {
  case work {
    Perform(_) -> True
    _ -> False
  }
}

/// Perform the pending work `which` keeps, until none is left.
fn perform_only(world: World, which: fn(Work) -> Bool) -> Nil {
  case list.find(listing.pending(world.system), which) {
    Error(Nil) -> Nil
    Ok(work) -> {
      assert system.perform(world.system, work) == Settled
      perform_only(world, which)
    }
  }
}

fn later(world: World, by: Duration) -> Nil {
  memory.advance(world.clock, by:)
}

fn due(after: Duration) {
  timestamp.add(t0(), after)
}

// The approval.

pub fn an_approval_the_model_approves_ends_with_nothing_armed_test() {
  use rig <- rig.each()
  let world = world(rig)
  open(world, "a1", "fine")
  assert an_approval(world, "a1").standing
    == Waiting(approval.model_time(), approval.ModelLate("a1"))
  assert timer(world, "approval", "a1", "model-late|a1").status == Armed
  listing.settle(world.system)
  assert an_approval(world, "a1") == Run(approval.Approved("model"), Ended)
  assert list.all(timers(world, "approval", "a1"), fn(row) {
    row.status != Armed
  })
  assert listing.parked(world.system) == []
}

pub fn the_models_deadline_hands_it_to_a_person_who_is_reminded_test() {
  use rig <- rig.each()
  let world = world(rig)
  open(world, "a2", "slow")
  // The model does not answer in time.
  later(world, approval.model_time())
  perform_only(world, is_fire)
  assert an_approval(world, "a2")
    == Run(
      approval.WithPerson("slow", 0),
      Waiting(approval.person_time(), approval.Overdue("a2")),
    )
  assert timer(world, "approval", "a2", "model-late|a2").status != Armed
  // Each time the person lets it pass, it is announced and armed again.
  later(world, approval.person_time())
  perform_only(world, is_fire)
  later(world, approval.person_time())
  perform_only(world, is_fire)
  assert an_approval(world, "a2").state == approval.WithPerson("slow", 2)
  assert overdue(world, "a2") == 2
  let row = timer(world, "approval", "a2", "overdue|a2")
  assert row.status == Armed
  assert row.generation == 3
  assert row.due == due(duration.add(approval.model_time(), hours(144)))
  // The person decides; the model's result comes after and changes nothing.
  verdict(world, "a2", "ana", True)
  assert an_approval(world, "a2") == Run(approval.Approved("ana"), Ended)
  assert timer(world, "approval", "a2", "overdue|a2").status == Disarmed
  assert list.any(listing.pending(world.system), is_call)
  listing.settle(world.system)
  assert an_approval(world, "a2") == Run(approval.Approved("ana"), Ended)
  assert listing.parked(world.system) == []
}

pub fn a_model_result_while_a_person_has_it_lets_the_deadline_run_on_test() {
  use rig <- rig.each()
  let world = world(rig)
  open(world, "a3", "slow")
  later(world, approval.model_time())
  perform_only(world, is_fire)
  let before = timer(world, "approval", "a3", "overdue|a3")
  later(world, hours(1))
  perform_only(world, is_call)
  assert an_approval(world, "a3").state == approval.WithPerson("slow", 0)
  assert timer(world, "approval", "a3", "overdue|a3") == before
}

pub fn a_deadline_the_rules_refuse_is_armed_again_test() {
  use rig <- rig.each()
  let world = world(rig)
  open(world, "a4", "unsure")
  listing.settle(world.system)
  assert an_approval(world, "a4").state == approval.WithPerson("unsure", 0)
  list.each([1, 2, 3], fn(_) {
    later(world, approval.person_time())
    perform_only(world, is_fire)
  })
  assert an_approval(world, "a4").state == approval.WithPerson("unsure", 3)
  // The rules refuse the fourth: the wait keeps a deadline, armed afresh.
  later(world, approval.person_time())
  perform_only(world, is_fire)
  assert an_approval(world, "a4")
    == Run(
      approval.WithPerson("unsure", 3),
      Waiting(approval.person_time(), approval.Overdue("a4")),
    )
  let row = timer(world, "approval", "a4", "overdue|a4")
  assert row.status == Armed
  assert row.generation == 5
  assert row.due == due(hours(48 * 5))
  assert overdue(world, "a4") == 3
  assert listing.parked(world.system) == []
}

pub fn a_late_firing_of_a_wait_left_runs_nothing_test() {
  use rig <- rig.each()
  let world = world(rig)
  open(world, "a5", "slow")
  later(world, approval.model_time())
  // Both are due: the model's result and its deadline.
  let assert Ok(late) = list.find(listing.pending(world.system), is_fire)
  perform_only(world, is_call)
  let after = an_approval(world, "a5")
  assert after.state == approval.WithPerson("slow", 0)
  assert system.perform(world.system, late) == Stale
  assert an_approval(world, "a5") == after
}

// The checkout.

pub fn a_late_firing_of_the_same_timeout_runs_nothing_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o1", "acc1", 5, 20)
  later(world, minutes(5))
  // The first wait's deadline is due, and the hold's answer not delivered.
  let assert [late] = list.filter(listing.pending(world.system), is_fire)
  perform_only(world, fn(work) { !is_fire(work) })
  assert an_order(world, "o1")
    == Run(
      checkout.Held("acc1", 5),
      Waiting(minutes(20), checkout.GiveUp("o1")),
    )
  let row = timer(world, "checkout", "o1", "give-up|o1")
  assert row.status == Armed
  assert row.generation == 2
  assert row.due == due(minutes(25))
  // The wait entered armed the same timeout again: the earlier instance
  // does not fire into it, even once the new one is due too.
  later(world, minutes(20))
  assert system.perform(world.system, late) == Stale
  assert an_order(world, "o1").state == checkout.Held("acc1", 5)
  // The new one does.
  perform_only(world, is_fire)
  assert an_order(world, "o1") == Run(checkout.GaveUp, Ended)
}

pub fn the_orders_deadline_before_the_holds_expiry_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o2", "acc2", 5, 20)
  listing.settle(world.system)
  assert an_order(world, "o2").state == checkout.Held("acc2", 5)
  later(world, minutes(20))
  listing.settle(world.system)
  assert an_order(world, "o2") == Run(checkout.GaveUp, Ended)
  // The hold expires after: its fact reaches an ended run.
  later(world, minutes(10))
  listing.settle(world.system)
  assert an_order(world, "o2") == Run(checkout.GaveUp, Ended)
  assert holds.available(an_account(world, "acc2")) == 10
  assert listing.parked(world.system) == []
}

pub fn the_holds_expiry_before_the_orders_deadline_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o3", "acc3", 5, 40)
  listing.settle(world.system)
  later(world, minutes(30))
  listing.settle(world.system)
  assert an_order(world, "o3") == Run(checkout.Expired, Ended)
  assert timer(world, "checkout", "o3", "give-up|o3").status == Disarmed
  later(world, minutes(10))
  assert listing.settle(world.system) == 0
  assert an_order(world, "o3") == Run(checkout.Expired, Ended)
  assert listing.parked(world.system) == []
}

pub fn a_paid_order_confirms_its_hold_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o4", "acc4", 5, 20)
  listing.settle(world.system)
  pay(world, "o4")
  listing.settle(world.system)
  assert an_order(world, "o4") == Run(checkout.Paid(5), Ended)
  later(world, hours(1))
  listing.settle(world.system)
  assert an_order(world, "o4") == Run(checkout.Paid(5), Ended)
  assert holds.available(an_account(world, "acc4")) == 5
  assert listing.parked(world.system) == []
}

pub fn a_run_shows_until_when_it_waits_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o5", "acc5", 5, 20)
  // Asked for its hold: it waits five minutes for the answer.
  assert system.armed(world.checkout, contract.partition("o5"))
    == Ok([system.Armed(checkout.GiveUp("o5"), due(minutes(5)))])
  later(world, minutes(1))
  listing.settle(world.system)
  // Held: the same timeout, armed again for the payment.
  assert system.armed(world.checkout, contract.partition("o5"))
    == Ok([system.Armed(checkout.GiveUp("o5"), due(minutes(21)))])
  // The hold it took expires on its own deadline, in the holds.
  assert system.armed(world.holds, contract.partition("acc5"))
    == Ok([system.Armed(holds.Expire("acc5", "o5"), due(minutes(31)))])
  pay(world, "o5")
  listing.settle(world.system)
  // Ended: nothing is armed, though the disarmed timer is still a row.
  assert system.armed(world.checkout, contract.partition("o5")) == Ok([])
  assert system.armed(world.holds, contract.partition("acc5")) == Ok([])
  assert system.armed(world.checkout, contract.partition("none")) == Ok([])
}

pub fn a_refused_hold_ends_the_order_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o5", "acc5", 50, 20)
  listing.settle(world.system)
  assert an_order(world, "o5") == Run(checkout.Lost(holds.OverLimit(10)), Ended)
  assert timer(world, "checkout", "o5", "give-up|o5").status == Disarmed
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
      let _ = system.perform(world.system, work)
      let #(again, random) = next(random, 3)
      let _ = case again {
        0 -> system.perform(world.system, work)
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

pub fn the_scenarios_in_any_order_end_as_in_order_test() {
  use rig <- rig.each()
  let in_order = run(rig, scenario(), in_order, Nil)
  assert in_order.0
    == [
      Run(approval.Approved("model"), Ended),
      Run(approval.Approved("ana"), Ended),
      Run(
        approval.WithPerson("unsure", 2),
        Waiting(approval.person_time(), approval.Overdue("a3")),
      ),
    ]
  assert in_order.1
    == [
      Run(checkout.GaveUp, Ended),
      Run(checkout.Expired, Ended),
      Run(checkout.Paid(5), Ended),
      Run(checkout.Lost(holds.OverLimit(10)), Ended),
    ]
  assert in_order.3 == []
  list.each(random.numbers(1, 20), fn(seed) {
    assert run(rig, scenario(), shuffled, Random(seed)) == in_order
  })
}
