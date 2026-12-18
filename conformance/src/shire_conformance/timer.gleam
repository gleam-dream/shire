//// Firing timers when the backend's clock says they are due.

import gleam/dict
import gleam/list
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied}
import shire/backend.{Armed, Disarmed, Fired}
import shire/contract
import shire/memory
import shire/system.{type StateMachine, type System, Settled, Stale}
import shire/work.{type Work, Fire, TimerId}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/counter
import shire_conformance/support/holds
import shire_conformance/support/ledger
import shire_conformance/support/listing
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_timer_fires_only_once_the_clock_passes_its_due_time),
    scenario.of(a_replaced_timer_never_fires),
    scenario.of(a_disarmed_timer_never_fires),
    scenario.of(a_timer_armed_by_a_delivered_fact_fires),
    scenario.of(a_timer_that_fires_late_changes_nothing),
    scenario.of(settle_ends_with_timers_waiting_on_the_clock),
    scenario.of(a_timer_armed_again_after_it_fired_is_another_instance),
    scenario.of(two_commands_are_two_timers_each_disarmed_by_its_own_command),
    scenario.of(a_timer_whose_firing_committed_is_not_armed),
  ]
}

type World {
  World(
    rig: Rig,
    system: System(Origin),
    backend: backend.Backend,
    clock: memory.Clock,
    tabs: StateMachine(
      tabs.Tab,
      tabs.Command,
      tabs.Timer,
      Nil,
      tabs.Refusal,
      Origin,
    ),
    counter: StateMachine(
      counter.State,
      counter.Command,
      counter.Timer,
      Nil,
      counter.Refusal,
      Origin,
    ),
  )
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: t0())
  world_on(rig, rig.backend(rig, clock), clock)
}

fn world_on(rig: Rig, backend: backend.Backend, clock: memory.Clock) -> World {
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let #(plan, counter_handle) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, fn(_) { counter.initial() }),
      ),
    )
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Ok(counter) = system.get(started, counter_handle)
  World(rig, started, backend, clock, tabs, counter)
}

fn send(world: World, id: String, command: tabs.Command) -> Nil {
  assert system.send(world.tabs, contract.id(id), origin.a_test(), command)
    == Applied(Nil)
  Nil
}

fn fires(world: World) -> List(Work) {
  list.filter(listing.pending(world.system), fn(work) {
    case work {
      Fire(_) -> True
      _ -> False
    }
  })
}

/// The tab's reminder, as armed the `generation`th time.
fn reminder(generation: Int) -> Work {
  Fire(TimerId(
    contract.name("tabs"),
    contract.partition("t1"),
    "remind|t1",
    generation,
  ))
}

fn timers(
  world: World,
  state_machine: String,
) -> List(#(String, backend.TimerStatus)) {
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      state_machine: contract.name(state_machine),
      partition: contract.partition("t1"),
    )
  list.map(snapshot.timers, fn(timer) { #(timer.signal, timer.status) })
}

fn a_timer_fires_only_once_the_clock_passes_its_due_time(rig: Rig) {
  let world = world(rig)
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  assert fires(world) == []
  memory.advance(world.clock, by: duration.minutes(59))
  assert fires(world) == []
  assert listing.perform(world.system, reminder(1)) == Stale
  memory.advance(world.clock, by: duration.minutes(1))
  assert fires(world) == [reminder(1)]
  assert listing.perform(world.system, reminder(1)) == Settled
  assert timers(world, "tabs") == [#("remind|t1", Fired)]
  // Fired twice, it applies once.
  assert listing.perform(world.system, reminder(1)) == Stale
  assert fires(world) == []
}

fn a_replaced_timer_never_fires(rig: Rig) {
  let world = world(rig)
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  memory.advance(world.clock, by: duration.minutes(10))
  send(world, "c3", tabs.Add("t1", 2))
  memory.advance(world.clock, by: duration.minutes(55))
  assert fires(world) == []
  assert listing.perform(world.system, reminder(1)) == Stale
  memory.advance(world.clock, by: duration.minutes(5))
  assert fires(world) == [reminder(2)]
  assert listing.perform(world.system, reminder(1)) == Stale
  assert listing.perform(world.system, reminder(2)) == Settled
}

fn a_disarmed_timer_never_fires(rig: Rig) {
  let world = world(rig)
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  send(world, "c3", tabs.Close("t1"))
  memory.advance(world.clock, by: duration.hours(2))
  assert fires(world) == []
  assert listing.perform(world.system, reminder(1)) == Stale
  assert timers(world, "tabs") == [#("remind|t1", Disarmed)]
}

/// The counter's summary of `t1`, as armed the `generation`th time.
fn summary(generation: Int) -> Work {
  Fire(TimerId(
    contract.name("counter"),
    contract.partition("t1"),
    "summarize|t1",
    generation,
  ))
}

fn summarized(world: World) -> counter.State {
  let assert Ok(state) = reads.state(world.counter, contract.partition("t1"))
  state
}

fn a_timer_armed_by_a_delivered_fact_fires(rig: Rig) {
  let world = world(rig)
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  let _ = listing.settle(world.system)
  assert timers(world, "counter") == [#("summarize|t1", Armed)]
  memory.advance(world.clock, by: duration.hours(1))
  assert list.contains(fires(world), summary(1))
  assert listing.perform(world.system, summary(1)) == Settled
  assert summarized(world) == counter.State(seen: [5], summarized: 1)
}

fn a_timer_that_fires_late_changes_nothing(rig: Rig) {
  let world = world(rig)
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  let _ = listing.settle(world.system)
  // The summary was made before its timer came due.
  assert system.send(
      world.counter,
      contract.id("s1"),
      origin.a_test(),
      counter.Summarize("t1"),
    )
    == Applied(Nil)
  let before = summarized(world)
  memory.advance(world.clock, by: duration.hours(3))
  assert listing.perform(world.system, summary(1)) == Settled
  assert summarized(world) == before
}

fn settle_ends_with_timers_waiting_on_the_clock(rig: Rig) {
  let world = world(rig)
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  let performed = listing.settle(world.system)
  assert performed > 0
  // The tab's reminder and the counter's summary are armed, not due.
  assert listing.settle(world.system) == 0
  memory.advance(world.clock, by: duration.hours(1))
  assert listing.settle(world.system) == 2
  assert listing.settle(world.system) == 0
}

fn a_timer_armed_again_after_it_fired_is_another_instance(rig: Rig) {
  let world = world(rig)
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  memory.advance(world.clock, by: duration.hours(1))
  assert listing.perform(world.system, reminder(1)) == Settled
  // The same command armed again: the same timer, a new instance.
  send(world, "c3", tabs.Add("t1", 2))
  assert timers(world, "tabs") == [#("remind|t1", Armed)]
  assert listing.perform(world.system, reminder(1)) == Stale
  memory.advance(world.clock, by: duration.hours(1))
  assert fires(world) == [reminder(2)]
  assert listing.perform(world.system, reminder(2)) == Settled
}

fn two_commands_are_two_timers_each_disarmed_by_its_own_command(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(holds.definition(rig.storage(rig, fn(_) { holds.initial() })))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(limits) = system.get(started, handle)
  let send = fn(id, command) {
    let assert Applied(_) =
      system.send(limits, contract.id(id), origin.a_test(), command)
  }
  send("c1", holds.SetLimit("a", 100))
  send("c2", holds.Place("a", "h1", 10))
  memory.advance(clock, by: duration.minutes(1))
  send("c3", holds.Place("a", "h2", 20))
  let expires = fn(hold, generation) {
    Fire(TimerId(holds.name(), contract.partition("a"), hold, generation))
  }
  let assert Ok(snapshot) =
    rig.snapshot(
      rig,
      of: backend,
      state_machine: holds.name(),
      partition: contract.partition("a"),
    )
  assert snapshot.timers
    == [
      backend.Timer(
        signal: "lapse|h1",
        due: timestamp.add(t0(), duration.minutes(30)),
        generation: 1,
        status: Armed,
        chain: work.Chain(
          work.Root(holds.name(), contract.partition("a"), contract.id("c2")),
          0,
        ),
      ),
      backend.Timer(
        signal: "lapse|h2",
        due: timestamp.add(t0(), duration.minutes(31)),
        generation: 1,
        status: Armed,
        chain: work.Chain(
          work.Root(holds.name(), contract.partition("a"), contract.id("c3")),
          0,
        ),
      ),
    ]
  // Confirming h1 disarms its lapse by the signal it fires.
  send("c4", holds.Confirm("a", "h1"))
  memory.advance(clock, by: duration.hours(1))
  assert list.filter(listing.pending(started), fn(work) {
      case work {
        Fire(_) -> True
        _ -> False
      }
    })
    == [expires("lapse|h2", 1)]
  assert listing.perform(started, expires("lapse|h1", 1)) == Stale
  assert listing.perform(started, expires("lapse|h2", 1)) == Settled
  assert reads.state(limits, contract.partition("a"))
    == Ok(holds.State(100, dict.from_list([#("h1", holds.Used(10))])))
}

// `armed` means "will fire".

fn a_timer_whose_firing_committed_is_not_armed(rig: Rig) {
  let clock = memory.clock(at: t0())
  let inner = rig.backend(rig, clock)
  let lose = count_new()
  // Once `lose` is up, every turn of the tabs commits and its answer is
  // lost: nothing after the commit is written.
  let backend =
    backend.Backend(..inner, turn: fn(name, partition, entry, work) {
      let ran = inner.turn(name, partition, entry, work)
      case name == contract.name("tabs") && count_of(lose) > 0 {
        True -> Error(backend.OutcomeUnknown(shire.CommitUnanswered("lost")))
        False -> ran
      }
    })
  let world = world_on(rig, backend, clock)
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  let assert Ok([_]) = reads.armed(world.tabs, contract.partition("t1"))
  memory.advance(world.clock, by: duration.hours(1))
  let _ = count_up(lose)
  let assert system.Retrying(_, _) = listing.perform(world.system, reminder(1))
  // The firing committed: whatever is still to be written, it will not
  // fire again.
  assert reads.armed(world.tabs, contract.partition("t1")) == Ok([])
  assert fires(world) == []
}

type Count

@external(erlang, "shire_conformance_ffi", "count_new")
fn count_new() -> Count

@external(erlang, "shire_conformance_ffi", "count_up")
fn count_up(count: Count) -> Int

@external(erlang, "shire_conformance_ffi", "count_of")
fn count_of(count: Count) -> Int
