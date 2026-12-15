//// Asks and their answers: the asked context reads an ask like any line
//// addressed to it, and in the same turn writes its answer, or its
//// refusal, back to the partition that asked.

import canton.{Applied, Crashed, NotWritten, Refused}
import canton/backend.{
  type Backend, Answer, Backend, Line, OutcomeUnknown, TurnCrashed, WasApplied,
  WasRefused,
}
import canton/contract
import canton/memory
import canton/system.{
  type Context, type System, Parked, Retrying, Settled, Stale,
}
import canton/work.{type Work, Deliver, Fire, LineId, TimerId}
import gleam/dict
import gleam/dynamic
import gleam/list
import gleam/option
import gleam/time/duration
import gleam/time/timestamp
import support/holds
import support/listing
import support/orders
import support/origin.{type Origin}
import support/rig.{type Rig}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

type Plan {
  Plan(
    plan: system.Plan(Origin),
    orders: system.Handle(orders.State, orders.Command, Nil, orders.Refusal),
    holds: system.Handle(
      holds.State,
      holds.Command,
      holds.Answer,
      holds.Refusal,
    ),
  )
}

type World {
  World(
    rig: Rig,
    plan: Plan,
    system: System(Origin),
    backend: Backend,
    clock: memory.Clock,
    orders: Context(orders.State, orders.Command, Nil, orders.Refusal, Origin),
    holds: Context(
      holds.State,
      holds.Command,
      holds.Answer,
      holds.Refusal,
      Origin,
    ),
  )
}

fn plan(rig: Rig) -> Plan {
  let #(plan, orders) =
    system.plan(origins: origin.codec())
    |> system.add(orders.definition(rig.storage(rig, orders.initial())))
  let #(plan, holds) =
    system.add(plan, holds.definition(rig.storage(rig, holds.initial())))
  Plan(plan, orders, holds)
}

fn on(rig: Rig, plan: Plan, backend: Backend, clock: memory.Clock) -> World {
  let options =
    system.Options(
      max_attempts: 2,
      pause: duration.seconds(1),
      longest_pause: duration.seconds(8),
      claim: duration.seconds(30),
      on_commit: option.None,
    )
  let assert Ok(started) = system.start_with(plan.plan, on: backend, options:)
  let assert Ok(orders) = system.get(started, plan.orders)
  let assert Ok(holds) = system.get(started, plan.holds)
  World(rig, plan, started, backend, clock, orders, holds)
}

/// Orders and holds, with a limit of 100 on the account `a`.
fn world(rig: Rig) -> World {
  let clock = memory.clock(at: t0())
  let world = on(rig, plan(rig), rig.backend(rig, clock), clock)
  assert system.send(
      world.holds,
      contract.id("limit"),
      origin.a_test(),
      holds.SetLimit("a", 100),
    )
    == Applied(holds.Done)
  world
}

fn start(world: World, order: String, amount: Int) -> Nil {
  assert system.send(
      world.orders,
      contract.id("start-" <> order),
      origin.a_test(),
      orders.Start(order, "a", amount),
    )
    == Applied(Nil)
  Nil
}

/// The ask the order `order` wrote, delivered to the holds.
fn ask(order: String) -> Work {
  Deliver(contract.name("holds"), ask_line(order))
}

fn ask_line(order: String) -> work.LineId {
  LineId(contract.name("orders"), contract.partition(order), 1)
}

fn holds_lines(world: World) -> List(backend.Line) {
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      context: holds.name(),
      partition: contract.partition("a"),
    )
  snapshot.lines
}

fn recorded(world: World) -> List(#(contract.Id, backend.Outcome)) {
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      context: holds.name(),
      partition: contract.partition("a"),
    )
  list.map(snapshot.recorded, fn(record) { #(record.id, record.outcome) })
}

/// The same world's contexts, on a backend that changes as `change` says.
fn with(world: World, change: fn(Backend) -> Backend) -> World {
  on(world.rig, world.plan, change(world.backend), world.clock)
}

/// A backend on which each turn commits and its reply is lost.
fn replies_lost(backend: Backend) -> Backend {
  Backend(..backend, turn: fn(name, partition, entry, work) {
    case backend.turn(name, partition, entry, work) {
      Ok(_) -> Error(OutcomeUnknown(canton.CommitUnanswered("lost")))
      Error(failure) -> Error(failure)
    }
  })
}

pub fn an_ask_reaches_the_context_it_asks_which_answers_in_its_turn_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o1", 30)
  assert list.contains(listing.pending(world.system), ask("o1"))
  assert listing.perform(world.system, ask("o1")) == Settled
  assert system.read(world.holds, contract.partition("a"))
    == Ok(holds.State(100, dict.from_list([#("o1", holds.Held(30))])))
  // The answer is the context's own, written with the inbox's codec, in
  // the turn that placed the hold, addressed back to the ask.
  assert holds_lines(world)
    == [
      Line(
        cause: system.id_of(ask("o1")),
        message: Answer(
          ask: ask_line("o1"),
          came: contract.Answered("hold-placed|o1|30"),
        ),
      ),
    ]
}

pub fn a_refused_ask_is_recorded_and_its_refusal_answered_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o2", 500)
  // Owed an answer, the refusal settles: it is the answer.
  assert listing.perform(world.system, ask("o2")) == Settled
  assert listing.parked(world.system) == []
  assert list.contains(recorded(world), #(
    system.id_of(ask("o2")),
    WasRefused("over-limit|100"),
  ))
  assert holds_lines(world)
    == [
      Line(
        cause: system.id_of(ask("o2")),
        message: Answer(
          ask: ask_line("o2"),
          came: contract.Refused("over-limit|100"),
        ),
      ),
    ]
}

pub fn an_ask_delivered_twice_writes_one_answer_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o1", 30)
  start(world, "o2", 500)
  let lost = with(world, replies_lost)
  // Each turn commits and its reply is lost: its place moved in that
  // commit, so it is not delivered again, and writes nothing more.
  let assert Retrying(work.Unknown(_), _) =
    listing.perform(lost.system, ask("o1"))
  let assert Retrying(work.Unknown(_), _) =
    listing.perform(lost.system, ask("o2"))
  let before = holds_lines(world)
  assert list.length(before) == 2
  assert !list.contains(listing.pending(world.system), ask("o1"))
  assert listing.perform(world.system, ask("o1")) == Stale
  assert listing.perform(world.system, ask("o2")) == Stale
  assert holds_lines(world) == before
  assert system.read(world.holds, contract.partition("a"))
    == Ok(holds.State(100, dict.from_list([#("o1", holds.Held(30))])))
}

pub fn the_same_command_sent_directly_writes_no_answer_test() {
  use rig <- rig.each()
  let world = world(rig)
  assert system.send(
      world.holds,
      contract.id("p1"),
      origin.a_test(),
      holds.Place("a", "h1", 30),
    )
    == Applied(holds.HoldPlaced("h1", 30))
  assert system.send(
      world.holds,
      contract.id("p2"),
      origin.a_test(),
      holds.Place("a", "h2", 500),
    )
    == Refused(holds.OverLimit(70))
  assert holds_lines(world) == []
  assert recorded(world)
    == [
      #(contract.id("limit"), WasApplied("done")),
      #(contract.id("p1"), WasApplied("hold-placed|h1|30")),
      #(contract.id("p2"), WasRefused("over-limit|70")),
    ]
}

pub fn asking_an_inbox_without_hearing_its_answer_writes_nothing_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(orders.deaf(rig.storage(rig, orders.initial())))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(deaf) = system.get(started, handle)
  let assert NotWritten(Crashed(_)) =
    system.send(
      deaf,
      contract.id("c1"),
      origin.a_test(),
      orders.Start("o1", "a", 30),
    )
  assert rig.snapshot(
      rig,
      of: backend,
      context: contract.name("orders"),
      partition: contract.partition("o1"),
    )
    == Ok(memory.Snapshot([], [], []))
}

pub fn an_ask_whose_receiver_crashes_parks_and_is_answered_once_retried_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o1", 30)
  let crashing =
    with(world, fn(backend) {
      Backend(..backend, turn: fn(name, partition, entry, work) {
        case name == holds.name() {
          True -> Error(TurnCrashed("the holds crashed"))
          False -> backend.turn(name, partition, entry, work)
        }
      })
    })
  let assert system.Retrying(..) = listing.perform(crashing.system, ask("o1"))
  memory.advance(world.clock, by: duration.minutes(1))
  let assert Parked(work.NotWritten(Crashed(_))) =
    listing.perform(crashing.system, ask("o1"))
  // Nothing was answered: the asker simply waits.
  assert holds_lines(world) == []
  assert system.read(world.orders, contract.partition("o1"))
    == Ok(orders.Waiting("a", 30))
  // A person retries it once the holds are well again.
  assert system.retry(world.system, ask("o1")) == Ok(Nil)
  assert listing.perform(world.system, ask("o1")) == Settled
  let assert [Line(message: Answer(came: contract.Answered(_), ..), ..)] =
    holds_lines(world)
  // And the answer flows to the asker.
  let _ = listing.settle(world.system)
  assert order(world, "o1") == orders.Held(30)
}

pub fn an_ask_a_person_skips_answers_its_asker_that_it_was_passed_over_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o1", 30)
  let crashing =
    with(world, fn(backend) {
      Backend(..backend, turn: fn(name, partition, entry, work) {
        case name == holds.name() {
          True -> Error(TurnCrashed("the holds crashed"))
          False -> backend.turn(name, partition, entry, work)
        }
      })
    })
  let assert system.Retrying(..) = listing.perform(crashing.system, ask("o1"))
  memory.advance(world.clock, by: duration.minutes(1))
  let assert Parked(_) = listing.perform(crashing.system, ask("o1"))
  // A person skips it: the holds answer, in the skip's transaction, that
  // it was passed over, by whom and why.
  let assert Ok(Nil) =
    system.skip(world.system, ask("o1"), by: "ana", because: "holds moved")
  let assert [
    Line(
      cause:,
      message: Answer(
        ask: asked,
        came: contract.PassedOver("ana", "holds moved"),
      ),
    ),
  ] = holds_lines(world)
  assert asked == ask_line("o1")
  assert cause == system.id_of(ask("o1"))
  let _ = listing.settle(world.system)
  assert order(world, "o1") == orders.PassedOver("ana", "holds moved")
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(5), [])
  assert report.violations == []
}

pub fn an_ask_of_a_context_not_in_the_system_is_refused_in_the_askers_turn_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(orders.definition(rig.storage(rig, orders.initial())))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(alone) = system.get(started, handle)
  assert system.send(
      alone,
      contract.id("c1"),
      origin.a_test(),
      orders.Start("o1", "a", 30),
    )
    == NotWritten(Crashed(
      "a tell or an ask addressed the inbox of holds at version 1, which the system does not have",
    ))
  assert listing.pending(started) == []
  assert listing.unrouted(started) == []
}

pub fn an_ask_whose_receiver_left_the_plan_is_unrouted_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(orders.definition(rig.storage(rig, orders.initial())))
  let #(with_holds, _) =
    system.add(plan, holds.definition(rig.storage(rig, holds.initial())))
  let assert Ok(first) = system.start(with_holds, on: backend)
  let assert Ok(orders) = system.get(first, handle)
  assert system.send(
      orders,
      contract.id("c1"),
      origin.a_test(),
      orders.Start("o1", "a", 30),
    )
    == Applied(Nil)
  // The system starts again without the holds: nobody reads the ask.
  let assert Ok(started) = system.start(plan, on: backend)
  assert listing.pending(started) == []
  assert listing.unrouted(started)
    == [system.AskUnread(ask_line("o1"), to: holds.name())]
}

// The answer reaches the asker.

fn order(world: World, order: String) -> orders.State {
  let assert Ok(state) = system.read(world.orders, contract.partition(order))
  state
}

/// The `seq`th line the holds wrote for the account `a`, delivered to the
/// orders.
fn answer(seq: Int) -> Work {
  Deliver(
    contract.name("orders"),
    LineId(holds.name(), contract.partition("a"), seq),
  )
}

fn order_snapshot(world: World, order: String) -> memory.Snapshot {
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      context: contract.name("orders"),
      partition: contract.partition(order),
    )
  snapshot
}

pub fn an_answer_reaches_the_asker_as_its_own_command_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o1", 30)
  assert listing.perform(world.system, ask("o1")) == Settled
  assert listing.pending(world.system) == [answer(1)]
  assert listing.perform(world.system, answer(1)) == Settled
  assert order(world, "o1") == orders.Held(30)
  // The order went on: its deadline is disarmed.
  let assert [backend.Timer(status: backend.Disarmed, ..)] =
    order_snapshot(world, "o1").timers
  assert listing.pending(world.system) == []
}

pub fn a_refusal_reaches_the_asker_typed_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o2", 500)
  assert listing.settle(world.system) == 2
  assert order(world, "o2") == orders.Lost(holds.OverLimit(100))
  assert listing.parked(world.system) == []
}

pub fn an_answer_delivered_twice_applies_once_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o1", 30)
  assert listing.perform(world.system, ask("o1")) == Settled
  let lost = with(world, replies_lost)
  let assert Retrying(work.Unknown(_), _) =
    listing.perform(lost.system, answer(1))
  let before = order_snapshot(world, "o1")
  assert listing.perform(world.system, answer(1)) == Stale
  assert order_snapshot(world, "o1") == before
  assert list.length(before.recorded) == 2
  // The answer ran under the id derived from its line.
  assert list.any(before.recorded, fn(record) {
    record.id == system.id_of(answer(1))
  })
  assert order(world, "o1") == orders.Held(30)
}

/// Write a line into the holds' partition `partition` directly, as only a
/// test can.
fn forge(world: World, partition: String, message: backend.Message) -> Nil {
  let cause = contract.id("forged-" <> partition)
  let assert Ok(_) =
    world.backend.turn(
      holds.name(),
      contract.partition(partition),
      backend.Entry(contract.id("forged"), backend.Unguarded),
      fn(_) {
        #(
          backend.Commit(
            record: backend.Record(
              cause,
              "d",
              WasApplied(""),
              backend.Direct("a forger|it forges"),
            ),
            lines: [Line(cause:, message:)],
            timers: [],
          ),
          dynamic.nil(),
        )
      },
    )
  Nil
}

pub fn an_answer_to_an_ask_never_made_parks_test() {
  use rig <- rig.each()
  let world = world(rig)
  // An ask the order never wrote.
  forge(
    world,
    "z",
    Answer(ask: ask_line("o9"), came: contract.Answered("done")),
  )
  let forged =
    Deliver(
      contract.name("orders"),
      LineId(holds.name(), contract.partition("z"), 1),
    )
  assert listing.pending(world.system) == [forged]
  assert listing.perform(world.system, forged)
    == Parked(work.NoSuchAsk(ask_line("o9")))
  // An ask the order did write, answered from a partition it never asked.
  start(world, "o1", 30)
  forge(
    world,
    "y",
    Answer(ask: ask_line("o1"), came: contract.Answered("done")),
  )
  let elsewhere =
    Deliver(
      contract.name("orders"),
      LineId(holds.name(), contract.partition("y"), 1),
    )
  assert listing.perform(world.system, elsewhere)
    == Parked(work.NoSuchAsk(ask_line("o1")))
  assert order(world, "o1") == orders.Waiting("a", 30)
}

pub fn a_late_answer_after_the_deadline_changes_nothing_test() {
  use rig <- rig.each()
  let world = world(rig)
  start(world, "o3", 30)
  memory.advance(world.clock, by: orders.deadline())
  let deadline =
    Fire(TimerId(
      contract.name("orders"),
      contract.partition("o3"),
      "give-up|o3",
      1,
    ))
  assert listing.perform(world.system, deadline) == Settled
  assert order(world, "o3") == orders.GaveUp
  // The ask is still answered, and the answer arrives late.
  let _ = listing.settle(world.system)
  assert order(world, "o3") == orders.GaveUp
  assert listing.parked(world.system) == []
  // The hold it placed is the holds' to expire.
  let assert Ok(holds.State(holds: placed, ..)) =
    system.read(world.holds, contract.partition("a"))
  assert dict.get(placed, "o3") == Ok(holds.Held(30))
}

pub fn an_answer_made_a_command_of_another_partition_is_a_defect_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, orders_handle) =
    system.plan(origins: origin.codec())
    |> system.add(orders.misrouted(rig.storage(rig, orders.initial())))
  let #(plan, holds_handle) =
    system.add(plan, holds.definition(rig.storage(rig, holds.initial())))
  let world = on(rig, Plan(plan, orders_handle, holds_handle), backend, clock)
  assert system.send(
      world.holds,
      contract.id("limit"),
      origin.a_test(),
      holds.SetLimit("a", 100),
    )
    == Applied(holds.Done)
  start(world, "o1", 30)
  assert listing.perform(world.system, ask("o1")) == Settled
  let assert system.Retrying(work.NotWritten(Crashed(_)), _) =
    listing.perform(world.system, answer(1))
  assert order(world, "o1") == orders.Waiting("a", 30)
  assert order(world, "elsewhere") == orders.New
}
