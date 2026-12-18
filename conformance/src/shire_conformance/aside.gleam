//// A person's acts on work set aside write only while the work waits. A
//// retry or a skip of work that no longer waits where the person saw it
//// parked (a firing whose deadline the run dropped or declared at another
//// instant since, work already passed, work another person skipped first)
//// answers `NotParked` and writes nothing: no track of a skip, no answer to
//// whoever asked, nothing fired, delivered or spent. A parked firing whose
//// deadline the run drops or moves leaves the parked list in the move that
//// drops or moves it, as its instance can never run again; the deadline
//// moved fires once, at its new instant, and the instance parked never.

import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire.{Applied}
import shire/backend.{type Backend, Backend, TurnCrashed}
import shire/contract
import shire/memory
import shire/system.{type StateMachine, type System, NotParked, Parked, Settled}
import shire/work.{type Work, Deliver, Fire, LineId}
import shire/workflow.{type Next, Rest, Wait}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/codecs
import shire_conformance/support/holds
import shire_conformance/support/listing
import shire_conformance/support/orders
import shire_conformance/support/origin.{type Origin}

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(
      a_parked_firing_whose_deadline_is_dropped_leaves_the_parked_list,
    ),
    scenario.of(a_retry_of_a_firing_whose_deadline_was_dropped_writes_nothing),
    scenario.of(a_skip_of_a_firing_whose_deadline_was_dropped_writes_nothing),
    scenario.of(
      a_retry_of_a_firing_whose_deadline_was_moved_writes_nothing_and_the_new_one_fires_once,
    ),
    scenario.of(
      a_skip_of_a_firing_whose_deadline_was_moved_writes_nothing_and_the_new_one_fires_once,
    ),
    scenario.of(a_second_skip_of_a_firing_writes_nothing),
    scenario.of(a_skip_of_an_ask_already_answered_writes_nothing),
    scenario.of(a_second_skip_of_an_ask_answers_it_no_second_time),
  ]
}

// A run that waits on deadlines.

pub type State {
  /// How many moves the rules made, and the deadlines they declare, each
  /// a wait and its minute.
  State(moves: Int, declared: List(#(Int, Int)))
}

pub type Command {
  /// Wait on these deadlines, in a new state.
  Go(waits: List(#(Int, Int)))
  /// Rest.
  Finish
}

pub type Timeout {
  Timeout(wait: Int)
}

fn t0() -> Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

fn minute(n: Int) -> Timestamp {
  timestamp.add(t0(), duration.minutes(n))
}

fn timers() -> contract.Codec(Timeout) {
  contract.Codec(
    encode: fn(timer: Timeout) { "w" <> int.to_string(timer.wait) },
    decode: fn(text) {
      case text {
        "w" <> n ->
          int.parse(n)
          |> result.map(Timeout)
          |> result.replace_error(contract.DecodeError("not a timer: " <> text))
        _ -> Error(contract.DecodeError("not a timer: " <> text))
      }
    },
  )
}

fn waiting(state: State) -> Next(State, Timeout) {
  case state.declared {
    [] -> Rest(state, [])
    [#(wait, at), ..rest] ->
      Wait(
        state,
        until: list.fold(
          rest,
          workflow.deadline(at: minute(at), fires: Timeout(wait)),
          fn(set, one) {
            workflow.also(set, at: minute(one.1), fires: Timeout(one.0))
          },
        ),
        effects: [],
      )
  }
}

type RunWorld {
  RunWorld(
    rig: Rig,
    backend: Backend,
    clock: memory.Clock,
    plan: system.Plan(Origin),
    handle: system.Handle(State, Command, Timeout, State, Nil),
    system: System(Origin),
    run: StateMachine(State, Command, Timeout, State, Nil, Origin),
  )
}

fn run_world(rig: Rig) -> RunWorld {
  let clock = memory.clock(at: minute(0))
  let run =
    shire.state_machine(
      named: contract.name("run"),
      storage: rig.storage(rig, fn(_) { State(0, []) }),
      evolve: workflow.evolve,
    )
    |> shire.accepts_answering(
      contract.inbox(
        of: contract.name("run"),
        commands: codecs.term(),
        key: fn(_) { contract.partition("p") },
      )
        |> contract.answering(with: codecs.term()),
      decide: workflow.deciding(fn(state: State, _at, command) {
        Ok(
          workflow.AnswerNow(case command {
            Go(waits:) -> waiting(State(state.moves + 1, waits))
            Finish -> Rest(State(state.moves + 1, []), [])
          }),
        )
      }),
      answer: fn(_command, state: State, _changes) { state },
    )
    |> shire.timers(
      codec: timers(),
      fire: workflow.reacting(fn(state: State, _at, _timer) {
        Ok(Rest(State(state.moves + 1, []), []))
      }),
    )
  let #(plan, handle) = system.plan(origins: origin.codec()) |> system.add(run)
  run_on(rig, rig.backend(rig, clock), clock, plan, handle)
}

fn run_on(
  rig: Rig,
  backend: Backend,
  clock: memory.Clock,
  plan: system.Plan(Origin),
  handle: system.Handle(State, Command, Timeout, State, Nil),
) -> RunWorld {
  let assert Ok(started) =
    system.start_with(
      plan,
      on: backend,
      options: system.Options(
        ..system.defaults(),
        max_attempts: 1,
        longest_pause: duration.seconds(30),
      ),
    )
  let assert Ok(run) = system.get(started, handle)
  RunWorld(rig:, backend:, clock:, plan:, handle:, system: started, run:)
}

fn go(world: RunWorld, id: String, waits: List(#(Int, Int))) -> Nil {
  let assert Applied(_) =
    system.send(world.run, contract.id(id), origin.a_test(), Go(waits))
  Nil
}

fn finish(world: RunWorld) -> Nil {
  let assert Applied(_) =
    system.send(world.run, contract.id("finish"), origin.a_test(), Finish)
  Nil
}

fn firings(world: RunWorld) -> List(Work) {
  listing.pending(world.system)
  |> list.filter(fn(work) {
    case work {
      Fire(_) -> True
      _ -> False
    }
  })
}

/// The firing of the deadline due at `at`, its turn crashing once on a
/// system that parks at once: parked.
fn parked_firing(world: RunWorld, at: Int) -> Work {
  memory.set(world.clock, to: minute(at))
  let crashing =
    run_on(
      world.rig,
      Backend(
        ..world.backend,
        turn: fn(name, partition, entry: backend.Entry, work) {
          case entry.guard {
            backend.Firing(..) -> Error(TurnCrashed("the firing crashed"))
            _ -> world.backend.turn(name, partition, entry, work)
          }
        },
      ),
      world.clock,
      world.plan,
      world.handle,
    )
  let assert [work] = firings(world)
  let assert Parked(_) = listing.perform(crashing.system, work)
  assert list.map(listing.parked(world.system), fn(one) { one.work }) == [work]
  work
}

fn armed(world: RunWorld) -> List(#(Int, Timestamp)) {
  let assert Ok(read) = system.read(world.run, contract.partition("p"))
  list.map(read.armed, fn(one) { #({ one.timer }.wait, one.due) })
}

fn state(world: RunWorld) -> State {
  let assert Ok(read) = system.read(world.run, contract.partition("p"))
  read.state
}

fn clean(world: System(Origin)) -> Nil {
  let assert Ok(report) = system.reconcile(world, duration.hours(24), [])
  assert report.violations == []
}

/// Nothing set aside, nothing offered to fire, now or an hour on, and the
/// firing parked is `Stale` performed.
fn nothing_left(world: RunWorld, parked: Work) -> Nil {
  assert listing.parked(world.system) == []
  assert listing.skipped(world.system) == []
  assert firings(world) == []
  memory.set(world.clock, to: minute(60))
  assert firings(world) == []
  assert listing.perform(world.system, parked) == system.Stale
  clean(world.system)
}

/// At minute `at` the deadline's instance `generation` is offered, fires
/// once, and nothing is offered after it.
fn fires_once(world: RunWorld, at at: Int, generation generation: Int) -> Nil {
  memory.set(world.clock, to: minute(at - 1))
  assert firings(world) == []
  memory.set(world.clock, to: minute(at))
  let assert [Fire(timer) as firing] = firings(world)
  assert timer.generation == generation
  assert listing.perform(world.system, firing) == Settled
  assert firings(world) == []
  memory.set(world.clock, to: minute(at + 60))
  assert firings(world) == []
}

fn a_parked_firing_whose_deadline_is_dropped_leaves_the_parked_list(rig: Rig) {
  let world = run_world(rig)
  go(world, "go", [#(1, 5)])
  let work = parked_firing(world, 5)
  finish(world)
  assert armed(world) == []
  nothing_left(world, work)
}

fn a_retry_of_a_firing_whose_deadline_was_dropped_writes_nothing(rig: Rig) {
  let world = run_world(rig)
  go(world, "go", [#(1, 5)])
  let work = parked_firing(world, 5)
  finish(world)
  assert system.retry(world.system, work) == Error(NotParked(work))
  assert state(world) == State(2, [])
  nothing_left(world, work)
}

fn a_skip_of_a_firing_whose_deadline_was_dropped_writes_nothing(rig: Rig) {
  let world = run_world(rig)
  go(world, "go", [#(1, 5)])
  let work = parked_firing(world, 5)
  finish(world)
  assert system.skip(world.system, work, by: "ana", because: "late")
    == Error(NotParked(work))
  assert state(world) == State(2, [])
  nothing_left(world, work)
}

fn a_retry_of_a_firing_whose_deadline_was_moved_writes_nothing_and_the_new_one_fires_once(
  rig: Rig,
) {
  let world = run_world(rig)
  go(world, "go", [#(1, 5)])
  let work = parked_firing(world, 5)
  go(world, "move", [#(1, 9)])
  assert listing.parked(world.system) == []
  assert system.retry(world.system, work) == Error(NotParked(work))
  assert listing.parked(world.system) == []
  assert listing.skipped(world.system) == []
  assert armed(world) == [#(1, minute(9))]
  assert listing.perform(world.system, work) == system.Stale
  fires_once(world, at: 9, generation: 2)
  assert state(world) == State(3, [])
  clean(world.system)
}

fn a_skip_of_a_firing_whose_deadline_was_moved_writes_nothing_and_the_new_one_fires_once(
  rig: Rig,
) {
  let world = run_world(rig)
  go(world, "go", [#(1, 5)])
  let work = parked_firing(world, 5)
  go(world, "move", [#(1, 9)])
  assert system.skip(world.system, work, by: "ana", because: "late")
    == Error(NotParked(work))
  assert listing.parked(world.system) == []
  assert listing.skipped(world.system) == []
  assert armed(world) == [#(1, minute(9))]
  fires_once(world, at: 9, generation: 2)
  assert state(world) == State(3, [])
  clean(world.system)
}

fn a_second_skip_of_a_firing_writes_nothing(rig: Rig) {
  let world = run_world(rig)
  go(world, "go", [#(1, 5), #(2, 30)])
  let work = parked_firing(world, 5)
  assert system.skip(world.system, work, by: "ana", because: "first") == Ok(Nil)
  assert system.skip(world.system, work, by: "bia", because: "second")
    == Error(NotParked(work))
  assert system.retry(world.system, work) == Error(NotParked(work))
  let assert [skipped] = listing.skipped(world.system)
  assert skipped.work == work && skipped.by == "ana"
  assert skipped.because == "first"
  assert listing.parked(world.system) == []
  assert armed(world) == [#(2, minute(30))]
  assert state(world) == State(1, [#(1, 5), #(2, 30)])
  clean(world.system)
}

// An ask and its answer.

type AskWorld {
  AskWorld(
    rig: Rig,
    backend: Backend,
    clock: memory.Clock,
    plan: system.Plan(Origin),
    orders_handle: system.Handle(
      orders.State,
      orders.Command,
      orders.Timer,
      Nil,
      orders.Refusal,
    ),
    holds_handle: system.Handle(
      holds.State,
      holds.Command,
      holds.Timer,
      holds.Answer,
      holds.Refusal,
    ),
    system: System(Origin),
  )
}

fn ask_world(rig: Rig) -> AskWorld {
  let clock = memory.clock(at: t0())
  let #(plan, orders_handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      orders.definition(rig.storage(rig, fn(_) { orders.initial() })),
    )
  let #(plan, holds_handle) =
    system.add(
      plan,
      holds.definition(rig.storage(rig, fn(_) { holds.initial() })),
    )
  let world =
    ask_on(
      rig,
      rig.backend(rig, clock),
      clock,
      plan,
      orders_handle,
      holds_handle,
    )
  let assert Ok(holds_machine) = system.get(world.system, holds_handle)
  assert system.send(
      holds_machine,
      contract.id("limit"),
      origin.a_test(),
      holds.SetLimit("a", 100),
    )
    == Applied(holds.Done)
  let assert Ok(orders_machine) = system.get(world.system, orders_handle)
  assert system.send(
      orders_machine,
      contract.id("start-o1"),
      origin.a_test(),
      orders.Start("o1", "a", 30),
    )
    == Applied(Nil)
  world
}

fn ask_on(
  rig: Rig,
  backend: Backend,
  clock: memory.Clock,
  plan: system.Plan(Origin),
  orders_handle,
  holds_handle,
) -> AskWorld {
  let assert Ok(started) =
    system.start_with(
      plan,
      on: backend,
      options: system.Options(..system.defaults(), max_attempts: 1),
    )
  AskWorld(
    rig:,
    backend:,
    clock:,
    plan:,
    orders_handle:,
    holds_handle:,
    system: started,
  )
}

fn ask() -> Work {
  Deliver(holds.name(), ask_line())
}

fn ask_line() -> work.LineId {
  LineId(contract.name("orders"), contract.partition("o1"), 1)
}

/// The ask parked: its turn crashes once, on a system that parks at once.
fn parked_ask(world: AskWorld) -> Nil {
  let crashing =
    ask_on(
      world.rig,
      Backend(..world.backend, turn: fn(name, partition, entry, work) {
        case name == holds.name() {
          True -> Error(TurnCrashed("the holds crashed"))
          False -> world.backend.turn(name, partition, entry, work)
        }
      }),
      world.clock,
      world.plan,
      world.orders_handle,
      world.holds_handle,
    )
  let assert Parked(_) = listing.perform(crashing.system, ask())
  assert list.map(listing.parked(world.system), fn(one) { one.work }) == [ask()]
}

/// Every answer the holds wrote to the ask.
fn answers(world: AskWorld) -> List(contract.Reply(String, String)) {
  let assert Ok(contents) =
    world.backend.contents(holds.name(), Some(contract.partition("a")))
  let asked = ask_line()
  list.flat_map(contents, fn(one) { one.lines })
  |> list.filter_map(fn(line) {
    case line.message {
      backend.Answer(ask:, came:) if ask == asked -> Ok(came)
      _ -> Error(Nil)
    }
  })
}

fn order(world: AskWorld) -> orders.State {
  let _ = listing.settle(world.system)
  let assert Ok(orders_machine) = system.get(world.system, world.orders_handle)
  let assert Ok(read) = system.read(orders_machine, contract.partition("o1"))
  read.state
}

fn a_skip_of_an_ask_already_answered_writes_nothing(rig: Rig) {
  let world = ask_world(rig)
  assert listing.perform(world.system, ask()) == Settled
  assert system.skip(world.system, ask(), by: "ana", because: "late")
    == Error(NotParked(ask()))
  assert system.retry(world.system, ask()) == Error(NotParked(ask()))
  let assert [contract.Answered(_)] = answers(world)
  assert listing.skipped(world.system) == []
  assert order(world) == orders.Held(30)
  clean(world.system)
}

fn a_second_skip_of_an_ask_answers_it_no_second_time(rig: Rig) {
  let world = ask_world(rig)
  parked_ask(world)
  assert system.skip(world.system, ask(), by: "ana", because: "first")
    == Ok(Nil)
  assert system.skip(world.system, ask(), by: "bia", because: "second")
    == Error(NotParked(ask()))
  assert system.retry(world.system, ask()) == Error(NotParked(ask()))
  assert answers(world) == [contract.PassedOver("ana", "first")]
  let assert [skipped] = listing.skipped(world.system)
  assert skipped.by == "ana"
  assert listing.parked(world.system) == []
  assert order(world) == orders.PassedOver("ana", "first")
  clean(world.system)
}
