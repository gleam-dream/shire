//// Delivering facts to the state machines that hear them, step by step.

import gleam/list
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied}
import shire/backend.{type Backend}
import shire/contract
import shire/memory
import shire/system.{type StateMachine, type System, Retrying, Settled, Stale}
import shire/work.{type Work, Deliver, LineId}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/counter
import shire_conformance/support/ids
import shire_conformance/support/ledger
import shire_conformance/support/listing
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/picky
import shire_conformance/support/reads
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_fact_reaches_every_listener_once),
    scenario.of(a_listener_added_later_catches_up_from_the_beginning),
    scenario.of(a_fact_kind_a_listener_does_not_hear_is_not_offered),
    scenario.of(a_fact_body_that_does_not_decode_is_tried_and_then_parked),
    scenario.of(no_id_a_caller_gives_is_the_id_of_a_delivery),
    scenario.of(a_fact_a_listener_ignores_settles_with_no_turn),
  ]
}

pub type World {
  World(
    system: System(Origin),
    backend: Backend,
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
    picky: StateMachine(
      List(Int),
      picky.Command,
      shire.NoTimer,
      Nil,
      picky.Refusal,
      Origin,
    ),
  )
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

/// tabs, a counter and a picky listener, both hearing what tabs added.
fn world_on(rig: Rig, backend: Backend, clock: memory.Clock) -> World {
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
  let #(plan, picky_handle) =
    system.add(
      plan,
      picky.definition(
        "picky",
        tabs.added("tabs"),
        rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Ok(counter) = system.get(started, counter_handle)
  let assert Ok(picky) = system.get(started, picky_handle)
  World(started, backend, clock, tabs, counter, picky)
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: t0())
  world_on(rig, rig.backend(rig, clock), clock)
}

fn send(world: World, id: String, command: tabs.Command) -> Nil {
  assert system.send(world.tabs, contract.id(id), origin.a_test(), command)
    == Applied(Nil)
  Nil
}

fn counted(world: World, tab: String) -> List(Int) {
  let assert Ok(state) = reads.state(world.counter, contract.partition(tab))
  state.seen
}

fn taken(world: World, tab: String) -> List(Int) {
  let assert Ok(taken) = reads.state(world.picky, contract.partition(tab))
  taken
}

fn heard_by(work: List(Work), name: String) -> List(Work) {
  list.filter(work, fn(work) {
    case work {
      Deliver(listener, _) -> listener == contract.name(name)
      _ -> False
    }
  })
}

fn line(partition: String, seq: Int) -> work.LineId {
  LineId(contract.name("tabs"), contract.partition(partition), seq)
}

fn a_fact_reaches_every_listener_once(rig: Rig) {
  let world = world(rig)
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  // The tab's turn wrote a tell (line 1) and a fact (line 2): only the
  // fact is offered to its listeners.
  let pending = listing.pending(world.system)
  assert heard_by(pending, "counter")
    == [Deliver(contract.name("counter"), line("t1", 2))]
  assert heard_by(pending, "picky")
    == [Deliver(contract.name("picky"), line("t1", 2))]
  let work = Deliver(contract.name("counter"), line("t1", 2))
  assert listing.perform(world.system, work) == Settled
  // Performed again, it is stale: nothing runs twice.
  assert listing.perform(world.system, work) == Stale
  assert counted(world, "t1") == [5]
  assert heard_by(listing.pending(world.system), "counter") == []
  send(world, "c3", tabs.Add("t1", 7))
  let _ = listing.settle(world.system)
  assert counted(world, "t1") == [5, 7]
  assert taken(world, "t1") == [5, 7]
  assert heard_by(listing.pending(world.system), "counter") == []
  assert heard_by(listing.pending(world.system), "picky") == []
}

fn a_listener_added_later_catches_up_from_the_beginning(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let first = world_on(rig, backend, clock)
  send(first, "c1", tabs.Open("t1"))
  send(first, "c2", tabs.Add("t1", 5))
  send(first, "c3", tabs.Add("t1", 6))
  let _ = listing.settle(first.system)
  // A second system on the same backend, with one more listener.
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let #(plan, late_handle) =
    system.add(
      plan,
      picky.definition(
        "late",
        tabs.added("tabs"),
        rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  let assert Ok(second) = system.start(plan, on: backend)
  let assert Ok(late) = system.get(second, late_handle)
  assert heard_by(listing.pending(second), "late")
    == [Deliver(contract.name("late"), line("t1", 2))]
  let _ = listing.settle(second)
  assert reads.state(late, contract.partition("t1")) == Ok([5, 6])
  // The first listeners heard each fact once.
  assert counted(first, "t1") == [5, 6]
}

fn a_fact_kind_a_listener_does_not_hear_is_not_offered(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let other_kind =
    contract.topic(
      of: contract.name("tabs"),
      kind: "removed",
      codec: contract.topic_codec(tabs.added("tabs")),
    )
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let #(plan, _) =
    system.add(
      plan,
      picky.definition(
        "other",
        other_kind,
        rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  assert system.send(tabs, contract.id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert system.send(
      tabs,
      contract.id("c2"),
      origin.a_test(),
      tabs.Add("t1", 5),
    )
    == Applied(Nil)
  assert heard_by(listing.pending(started), "other") == []
}

fn a_fact_body_that_does_not_decode_is_tried_and_then_parked(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let #(plan, _) =
    system.add(
      plan,
      picky.definition(
        "broken",
        picky.unreadable("tabs"),
        rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  let options = system.Options(..system.defaults(), max_attempts: 2)
  let assert Ok(started) = system.start_with(plan, on: backend, options:)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  assert system.send(tabs, contract.id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert system.send(
      tabs,
      contract.id("c2"),
      origin.a_test(),
      tabs.Add("t1", 5),
    )
    == Applied(Nil)
  let work = Deliver(contract.name("broken"), line("t1", 2))
  let assert Retrying(why: work.NotWritten(shire.Undecodable(_)), at: _) =
    listing.perform(started, work)
  // Not offered again until the clock passes the pause.
  assert heard_by(listing.pending(started), "broken") == []
  assert system.perform(started, work) == Stale
  memory.advance(clock, by: duration.minutes(10))
  let assert system.Parked(work.NotWritten(shire.Undecodable(_))) =
    listing.perform(started, work)
  assert heard_by(listing.pending(started), "broken") == []
}

fn no_id_a_caller_gives_is_the_id_of_a_delivery(rig: Rig) {
  let world = world(rig)
  send(world, "c1", tabs.Open("t1"))
  send(world, "c2", tabs.Add("t1", 5))
  let work = Deliver(contract.name("picky"), line("t1", 2))
  let derived = ids.of(work, into: "t1")
  // Whatever text a caller picks, even the text that names the derived
  // id, its id is another id: `contract.id` builds only a caller's.
  list.each(
    [
      contract.id_key(derived),
      "shire:deliver:5:picky4:tabs2:t12",
    ],
    fn(text) {
      assert contract.id(text) != derived
      assert contract.id_key(contract.id(text)) != contract.id_key(derived)
      assert system.send(
          world.picky,
          contract.id(text),
          origin.a_test(),
          picky.Take("t1", 1),
        )
        == Applied(Nil)
    },
  )
  // So the delivery still applies, as itself.
  assert listing.perform(world.system, work) == Settled
  assert taken(world, "t1") == [1, 1, 5]
}

fn a_fact_a_listener_ignores_settles_with_no_turn(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let #(plan, big_handle) =
    system.add(
      plan,
      picky.ignoring(
        "big",
        tabs.added("tabs"),
        below: 10,
        storage: rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Ok(big) = system.get(started, big_handle)
  let send = fn(id, command) {
    assert system.send(tabs, contract.id(id), origin.a_test(), command)
      == Applied(Nil)
  }
  send("o1", tabs.Open("t1"))
  send("a1", tabs.Add("t1", 5))
  send("a2", tabs.Add("t1", 20))
  // The first fact is ignored: it settles, and no turn of big ran for it.
  let first =
    Deliver(
      contract.name("big"),
      LineId(contract.name("tabs"), contract.partition("t1"), 2),
    )
  assert listing.perform(started, first) == Settled
  let assert Ok(snapshot) =
    rig.snapshot(
      rig,
      of: backend,
      state_machine: contract.name("big"),
      partition: contract.partition("t1"),
    )
  assert snapshot.recorded == []
  let _ = listing.settle(started)
  assert reads.state(big, contract.partition("t1")) == Ok([20])
  let assert Ok(report) = system.reconcile(started, duration.minutes(1), [])
  assert report.violations == []
}
