//// Firing timers when the backend's clock says they are due.

import canton.{Applied}
import canton/backend.{Armed, Disarmed, Fired}
import canton/contract
import canton/memory
import canton/system.{type Context, type System, Settled, Stale}
import canton/work.{type Work, Deliver, Fire, LineId, Listener, TimerId}
import gleam/list
import gleam/time/duration
import gleam/time/timestamp
import support/counter
import support/tabs

type World {
  World(
    system: System,
    backend: backend.Backend,
    clock: memory.Clock,
    tabs: Context(tabs.Tab, tabs.Command, tabs.Refusal),
    counter: Context(counter.State, counter.Command, counter.Refusal),
  )
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

fn world() -> World {
  let clock = memory.clock(at: t0())
  let backend = memory.backend(clock)
  let #(plan, tabs_handle) =
    system.system()
    |> system.add(tabs.definition(
      "tabs",
      memory.storage(tabs.initial(), tabs.decider()),
    ))
  let #(plan, counter_handle) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        memory.storage(counter.initial(), counter.decider("counter")),
      ),
    )
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Ok(counter) = system.get(started, counter_handle)
  World(started, backend, clock, tabs, counter)
}

fn send(world: World, id: String, command: tabs.Command) -> Nil {
  assert system.send(world.tabs, contract.id(id), command) == Applied
  Nil
}

fn fires(world: World) -> List(Work) {
  list.filter(system.pending(world.system), fn(work) {
    case work {
      Fire(_) -> True
      _ -> False
    }
  })
}

fn reminder(armed_by: String) -> Work {
  Fire(TimerId(
    contract.name("tabs"),
    contract.partition("t1"),
    "remind",
    contract.id(armed_by),
  ))
}

fn timers(
  world: World,
  context: String,
) -> List(#(String, backend.TimerStatus)) {
  let assert Ok(snapshot) =
    memory.snapshot(
      of: world.backend,
      context: contract.name(context),
      partition: contract.partition("t1"),
    )
  list.map(snapshot.timers, fn(timer) { #(timer.key, timer.status) })
}

pub fn a_timer_fires_only_once_the_clock_passes_its_due_time_test() {
  let world = world()
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  assert fires(world) == []
  memory.advance(world.clock, by: duration.minutes(59))
  assert fires(world) == []
  assert system.perform(world.system, reminder("c2")) == Stale
  memory.advance(world.clock, by: duration.minutes(1))
  assert fires(world) == [reminder("c2")]
  assert system.perform(world.system, reminder("c2")) == Settled
  assert timers(world, "tabs") == [#("remind", Fired)]
  // Fired twice, it applies once.
  assert system.perform(world.system, reminder("c2")) == Stale
  assert fires(world) == []
}

pub fn a_replaced_timer_never_fires_test() {
  let world = world()
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  memory.advance(world.clock, by: duration.minutes(10))
  send(world, "c3", tabs.Add("t1", 2))
  memory.advance(world.clock, by: duration.minutes(55))
  assert fires(world) == []
  assert system.perform(world.system, reminder("c2")) == Stale
  memory.advance(world.clock, by: duration.minutes(5))
  assert fires(world) == [reminder("c3")]
  assert system.perform(world.system, reminder("c2")) == Stale
  assert system.perform(world.system, reminder("c3")) == Settled
}

pub fn a_disarmed_timer_never_fires_test() {
  let world = world()
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  send(world, "c3", tabs.Close("t1"))
  memory.advance(world.clock, by: duration.hours(2))
  assert fires(world) == []
  assert system.perform(world.system, reminder("c2")) == Stale
  assert timers(world, "tabs") == [#("remind", Disarmed)]
}

/// The counter's summary, armed by the delivery of the tab's `seq`th line.
fn summary(world: World, seq: Int) -> Work {
  let delivery =
    Deliver(
      Listener(contract.name("counter")),
      LineId(contract.name("tabs"), contract.partition("t1"), seq),
    )
  let _ = world
  Fire(TimerId(
    contract.name("counter"),
    contract.partition("t1"),
    "summary",
    system.id_of(delivery),
  ))
}

fn summarized(world: World) -> counter.State {
  let assert Ok(state) = system.read(world.counter, contract.partition("t1"))
  state
}

pub fn a_timer_armed_by_a_delivered_fact_fires_test() {
  let world = world()
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  let _ = system.settle(world.system)
  assert timers(world, "counter") == [#("summary", Armed)]
  memory.advance(world.clock, by: duration.hours(1))
  assert list.contains(fires(world), summary(world, 2))
  assert system.perform(world.system, summary(world, 2)) == Settled
  assert summarized(world) == counter.State(seen: [5], summarized: 1)
}

pub fn a_timer_whose_turn_committed_but_was_not_spent_applies_once_test() {
  let world = world()
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  let _ = system.settle(world.system)
  memory.advance(world.clock, by: duration.hours(1))
  // As if a copy fired it and crashed before it marked the timer spent:
  // the turn ran under the timer's id.
  let fire = summary(world, 2)
  assert system.send(world.counter, system.id_of(fire), counter.Summarize("t1"))
    == Applied
  assert summarized(world).summarized == 1
  assert system.perform(world.system, fire) == Settled
  assert system.perform(world.system, fire) == Stale
  assert summarized(world) == counter.State(seen: [5], summarized: 1)
  assert timers(world, "counter") == [#("summary", Fired)]
}

pub fn a_timer_that_fires_late_changes_nothing_test() {
  let world = world()
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  let _ = system.settle(world.system)
  // The summary was made before its timer came due.
  assert system.send(world.counter, contract.id("s1"), counter.Summarize("t1"))
    == Applied
  let before = summarized(world)
  memory.advance(world.clock, by: duration.hours(3))
  assert system.perform(world.system, summary(world, 2)) == Settled
  assert summarized(world) == before
}

pub fn settle_ends_with_timers_waiting_on_the_clock_test() {
  let world = world()
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  let performed = system.settle(world.system)
  assert performed > 0
  // The tab's reminder and the counter's summary are armed, not due.
  assert system.settle(world.system) == 0
  memory.advance(world.clock, by: duration.hours(1))
  assert system.settle(world.system) == 2
  assert system.settle(world.system) == 0
}
