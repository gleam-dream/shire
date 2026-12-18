//// What a delivery or a timer does with each answer, and parked work in a
//// person's hands.

import gleam/dynamic
import gleam/int
import gleam/list
import gleam/option
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied, Busy, CommitUnanswered, Crashed, Unavailable, Undecodable}
import shire/backend.{
  type Backend, Arm, Backend, Commit, Decided, LockNotTaken, OutcomeUnknown,
  StoreDown, WasApplied,
}
import shire/contract
import shire/memory
import shire/system.{
  type StateMachine, type System, NotParked, Parked, ParkedWork, Retrying,
  Settled, SkippedWork, Stale,
}
import shire/work.{type Work, Deliver, Fire, LineId, TimerId}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/counter
import shire_conformance/support/gate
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
    scenario.of(applied_settles),
    scenario.of(
      a_signal_set_aside_parks_at_once_and_holds_only_its_partition_for_its_listener,
    ),
    scenario.of(an_id_used_for_other_content_parks_at_once),
    scenario.of(a_receiver_that_cannot_answer_is_tried_again_and_never_parked),
    scenario.of(an_unknown_outcome_that_was_written_settles_once),
    scenario.of(
      what_waits_is_recorded_and_passes_once_what_it_waits_for_arrives,
    ),
    scenario.of(counted_failures_park_exactly_at_max_attempts),
    scenario.of(tries_that_do_not_count_do_not_bring_parking_closer),
    scenario.of(a_parked_line_is_retried_by_a_person),
    scenario.of(a_parked_line_skipped_by_a_person_lets_its_partition_go_on),
    scenario.of(timers_follow_the_same_rule),
    scenario.of(a_skip_moves_the_place_and_records_who_and_why_in_one_operation),
    scenario.of(a_timer_skip_spends_it_in_the_same_operation),
  ]
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

/// tabs, heard by a counter, a gate (which waits for the counter) and a
/// picky listener, and the ledger the tabs tell. Built once per world, so
/// every system started from it shares its state machines' storage.
type Plan {
  Plan(
    plan: system.Plan(Origin),
    tabs: system.Handle(tabs.Tab, tabs.Command, tabs.Timer, Nil, tabs.Refusal),
    counter: system.Handle(
      counter.State,
      counter.Command,
      counter.Timer,
      Nil,
      counter.Refusal,
    ),
    gate: system.Handle(
      gate.State,
      gate.Command,
      shire.NoTimer,
      Nil,
      gate.Refusal,
    ),
    picky: system.Handle(
      List(Int),
      picky.Command,
      shire.NoTimer,
      Nil,
      picky.Refusal,
    ),
  )
}

fn plan(rig: Rig) -> Plan {
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, counter) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, fn(_) { counter.initial() }),
      ),
    )
  let #(plan, gate) =
    system.add(
      plan,
      gate.definition(
        "gate",
        "tabs",
        "counter",
        rig.storage(rig, fn(_) { gate.initial() }),
      ),
    )
  let #(plan, picky) =
    system.add(
      plan,
      picky.definition(
        "picky",
        tabs.added("tabs"),
        rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  let #(plan, _) =
    system.add(plan, ledger.definition(rig.storage(rig, fn(_) { [] })))
  Plan(plan, tabs, counter, gate, picky)
}

type World {
  World(
    rig: Rig,
    plan: Plan,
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
    gate: StateMachine(
      gate.State,
      gate.Command,
      shire.NoTimer,
      Nil,
      gate.Refusal,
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

fn options(max_attempts: Int) -> system.Options {
  system.Options(
    ..system.defaults(),
    max_attempts:,
    pause: duration.seconds(1),
    longest_pause: duration.seconds(8),
    claim: duration.seconds(30),
  )
}

fn on(
  rig: Rig,
  plan: Plan,
  backend: Backend,
  clock: memory.Clock,
  max_attempts: Int,
) -> World {
  let assert Ok(started) =
    system.start_with(plan.plan, on: backend, options: options(max_attempts))
  let assert Ok(tabs) = system.get(started, plan.tabs)
  let assert Ok(counter) = system.get(started, plan.counter)
  let assert Ok(gate) = system.get(started, plan.gate)
  let assert Ok(picky) = system.get(started, plan.picky)
  World(rig, plan, started, backend, clock, tabs, counter, gate, picky)
}

/// A world with tabs `t1` and `t2` open and the amounts given added, in
/// order, as `add-<tab>-<i>`; nothing delivered yet.
fn world(rig: Rig, max_attempts: Int, amounts: List(#(String, Int))) -> World {
  let clock = memory.clock(at: t0())
  let world = on(rig, plan(rig), rig.backend(rig, clock), clock, max_attempts)
  let send = fn(id, command) {
    assert system.send(world.tabs, contract.id(id), origin.a_test(), command)
      == Applied(Nil)
  }
  send("open-t1", tabs.Open("t1"))
  send("open-t2", tabs.Open("t2"))
  list.index_map(amounts, fn(added, i) {
    send(
      "add-" <> added.0 <> "-" <> int.to_string(i),
      tabs.Add(added.0, added.1),
    )
  })
  world
}

/// The same world's state machines, on a backend whose turns of `state_machine`
/// all fail with `failure`; with `after_commit`, each turn commits first and
/// its answer is lost.
fn failing(
  world: World,
  state_machine: String,
  failure: backend.TurnFailure,
  after_commit: Bool,
) -> World {
  let inner = world.backend
  let backend =
    Backend(..inner, turn: fn(name, partition, entry, work) {
      case name == contract.name(state_machine), after_commit {
        False, _ -> inner.turn(name, partition, entry, work)
        True, False -> Error(failure)
        True, True -> {
          let _ = inner.turn(name, partition, entry, work)
          Error(failure)
        }
      }
    })
  on(world.rig, world.plan, backend, world.clock, world_max_attempts)
}

const world_max_attempts = 2

/// The fact of the `nth` addition to a tab, from 1, as delivered to
/// `listener`. Each addition writes a tell, then a fact.
fn fact(listener: String, tab: String, nth: Int) -> Work {
  Deliver(
    contract.name(listener),
    LineId(contract.name("tabs"), contract.partition(tab), nth * 2),
  )
}

fn heard_by(world: World, listener: String) -> List(Work) {
  list.filter(listing.pending(world.system), fn(work) {
    case work {
      Deliver(name, _) -> name == contract.name(listener)
      _ -> False
    }
  })
}

fn taken(world: World, tab: String) -> List(Int) {
  let assert Ok(taken) = reads.state(world.picky, contract.partition(tab))
  taken
}

fn later(world: World) -> Nil {
  memory.advance(world.clock, by: duration.minutes(1))
}

fn applied_settles(rig: Rig) {
  let world = world(rig, 2, [#("t1", 5)])
  assert listing.perform(world.system, fact("picky", "t1", 1)) == Settled
  assert taken(world, "t1") == [5]
}

fn a_signal_set_aside_parks_at_once_and_holds_only_its_partition_for_its_listener(
  rig: Rig,
) {
  let world = world(rig, 5, [#("t1", 60), #("t1", 7), #("t2", 8)])
  assert listing.perform(world.system, fact("picky", "t1", 1))
    == Parked(work.SetAside("too much: 60"))
  let _ = listing.settle(world.system)
  // The picky listener's t1 waits behind its parked line; its t2 and the
  // other listeners' t1 went on.
  assert taken(world, "t1") == []
  assert taken(world, "t2") == [8]
  assert heard_by(world, "picky") == []
  assert listing.parked(world.system)
    == [
      ParkedWork(
        work: fact("picky", "t1", 1),
        why: work.SetAside("too much: 60"),
        tries: 1,
        since: t0(),
      ),
    ]
  let assert Ok(counted) = reads.state(world.counter, contract.partition("t1"))
  assert counted.seen == [60, 7]
}

fn an_id_used_for_other_content_parks_at_once(rig: Rig) {
  let world = world(rig, 5, [#("t1", 5)])
  let work = fact("picky", "t1", 1)
  // Someone sent the listener a command under the delivery's id: the
  // signal's turn finds it taken by another.
  assert system.send(
      world.picky,
      ids.of(work, into: "t1"),
      origin.a_test(),
      picky.Take("t1", 1),
    )
    == Applied(Nil)
  assert listing.perform(world.system, work) == Parked(work.Conflict)
}

fn a_receiver_that_cannot_answer_is_tried_again_and_never_parked(rig: Rig) {
  list.each(
    [
      #(LockNotTaken, work.NotWritten(Busy)),
      #(backend.Unanswered("away"), work.NotWritten(Unavailable)),
      #(
        OutcomeUnknown(CommitUnanswered("lost")),
        work.Unknown(CommitUnanswered("lost")),
      ),
    ],
    fn(row) {
      let #(failure, why) = row
      let world = world(rig, world_max_attempts, [#("t1", 5)])
      let down = failing(world, "picky", failure, False)
      let work = fact("picky", "t1", 1)
      // Many more tries than max_attempts, and never parked. The pause
      // grows from 1 second, doubling, up to 8.
      let pauses =
        list.map(list.repeat(Nil, 12), fn(_) {
          let now = memory.now(world.clock)
          let assert Retrying(why: seen, at:) =
            listing.perform(down.system, work)
          assert seen == why
          // Not offered again before its time.
          assert !list.contains(listing.pending(down.system), work)
          assert system.perform(world.system, work) == Stale
          memory.set(world.clock, to: at)
          timestamp.difference(now, at)
        })
      assert list.take(pauses, 5)
        == [
          duration.seconds(1),
          duration.seconds(2),
          duration.seconds(4),
          duration.seconds(8),
          duration.seconds(8),
        ]
      assert listing.parked(down.system) == []
      // Once the receiver answers, it settles.
      assert listing.perform(world.system, work) == Settled
      assert taken(world, "t1") == [5]
    },
  )
}

fn an_unknown_outcome_that_was_written_settles_once(rig: Rig) {
  let world = world(rig, world_max_attempts, [#("t1", 5)])
  let lost =
    failing(world, "picky", OutcomeUnknown(CommitUnanswered("lost")), True)
  let work = fact("picky", "t1", 1)
  let assert Retrying(why: work.Unknown(_), at:) =
    listing.perform(lost.system, work)
  memory.set(world.clock, to: at)
  // Its commit moved the listener's place: it is not delivered again.
  assert listing.perform(world.system, work) == Stale
  assert listing.pending(world.system) == []
  assert taken(world, "t1") == [5]
}

fn what_waits_is_recorded_and_passes_once_what_it_waits_for_arrives(rig: Rig) {
  let world = world(rig, 5, [#("t1", 5)])
  // Heard before the count: the gate records it as waiting.
  assert listing.perform(world.system, fact("gate", "t1", 1)) == Settled
  assert reads.state(world.gate, contract.partition("t1"))
    == Ok(gate.State(counted: 0, passed: [], waiting: [5]))
  // The counter counts, its fact reaches the gate.
  let _ = listing.settle(world.system)
  assert reads.state(world.gate, contract.partition("t1"))
    == Ok(gate.State(counted: 1, passed: [5], waiting: []))
  assert listing.parked(world.system) == []
}

fn counted_failures_park_exactly_at_max_attempts(rig: Rig) {
  // The counter crashes on 13.
  let world = world(rig, 3, [#("t1", 13)])
  let work = fact("counter", "t1", 1)
  let assert Retrying(work.NotWritten(Crashed(_)), _) =
    listing.perform(world.system, work)
  later(world)
  let assert Retrying(work.NotWritten(Crashed(_)), _) =
    listing.perform(world.system, work)
  later(world)
  let assert Parked(work.NotWritten(Crashed(_))) =
    listing.perform(world.system, work)
  let assert [ParkedWork(work: parked, tries: 3, ..)] =
    listing.parked(world.system)
  assert parked == work
}

fn tries_that_do_not_count_do_not_bring_parking_closer(rig: Rig) {
  let world = world(rig, world_max_attempts, [#("t1", 13)])
  let busy = failing(world, "counter", LockNotTaken, False)
  let work = fact("counter", "t1", 1)
  list.each(list.repeat(Nil, 4), fn(_) {
    let assert Retrying(work.NotWritten(Busy), at) =
      listing.perform(busy.system, work)
    memory.set(world.clock, to: at)
  })
  let assert Retrying(work.NotWritten(Crashed(_)), at) =
    listing.perform(world.system, work)
  memory.set(world.clock, to: at)
  let assert Parked(work.NotWritten(Crashed(_))) =
    listing.perform(world.system, work)
  let assert [ParkedWork(tries: 6, ..)] = listing.parked(world.system)
}

fn a_parked_line_is_retried_by_a_person(rig: Rig) {
  let world = world(rig, 1, [#("t1", 13), #("t1", 4)])
  let work = fact("counter", "t1", 1)
  let assert Parked(_) = listing.perform(world.system, work)
  assert system.retry(world.system, fact("counter", "t1", 2))
    == Error(NotParked(fact("counter", "t1", 2)))
  assert system.retry(world.system, work) == Ok(Nil)
  assert listing.parked(world.system) == []
  // Offered again at once, its tries counted afresh.
  assert list.contains(listing.pending(world.system), work)
  let assert Parked(_) = listing.perform(world.system, work)
  let assert [ParkedWork(tries: 1, ..)] = listing.parked(world.system)
}

fn a_parked_line_skipped_by_a_person_lets_its_partition_go_on(rig: Rig) {
  let world = world(rig, 1, [#("t1", 60), #("t1", 7)])
  let work = fact("picky", "t1", 1)
  let assert Parked(_) = listing.perform(world.system, work)
  later(world)
  assert system.skip(world.system, work, by: "ana", because: "a test amount")
    == Ok(Nil)
  assert system.skip(world.system, work, by: "ana", because: "again")
    == Error(NotParked(work))
  assert listing.parked(world.system) == []
  assert listing.skipped(world.system)
    == [
      SkippedWork(
        work:,
        by: "ana",
        because: "a test amount",
        at: timestamp.add(t0(), duration.minutes(1)),
      ),
    ]
  let _ = listing.settle(world.system)
  assert taken(world, "t1") == [7]
}

/// Arm a timer in the tab `t1` directly, firing the signal written as
/// given, due now.
fn arm(world: World, signal: String) -> Work {
  let cause = contract.id("arm-" <> signal)
  let assert Ok(_) =
    world.backend.turn(
      contract.name("tabs"),
      contract.partition("t1"),
      backend.Entry(contract.id("forged"), backend.Unguarded),
      fn(_) {
        #(
          Commit(
            record: Decided(
              cause,
              "d",
              WasApplied(""),
              backend.Direct("a test|it arms"),
              memory.now(world.clock),
            ),
            lines: [],
            timers: [
              Arm(signal:, due: memory.now(world.clock)),
            ],
            owes: option.None,
            settled: [],
          ),
          dynamic.nil(),
        )
      },
    )
  Fire(TimerId(contract.name("tabs"), contract.partition("t1"), signal, 1))
}

fn timers_follow_the_same_rule(rig: Rig) {
  let world = world(rig, 1, [])
  assert system.send(
      world.tabs,
      contract.id("close-t1"),
      origin.a_test(),
      tabs.Close("t1"),
    )
    == Applied(Nil)
  // A timer whose firing the rules set aside parks at once: a reminder
  // for a tab not open.
  let aside = arm(world, "remind|t1")
  assert listing.perform(world.system, aside)
    == Parked(work.SetAside("a reminder for a tab not open"))
  // One that does not decode parks once its tries reach max_attempts.
  let unreadable = arm(world, "garbage")
  let assert Parked(work.NotWritten(Undecodable(_))) =
    listing.perform(world.system, unreadable)
  assert list.map(listing.parked(world.system), fn(parked) { parked.work })
    == [aside, unreadable]
  assert listing.pending(world.system) == []
  // Retried, it is offered again; skipped, it is spent and never fires.
  assert system.retry(world.system, unreadable) == Ok(Nil)
  assert listing.pending(world.system) == [unreadable]
  let assert Parked(_) = listing.perform(world.system, unreadable)
  assert system.skip(world.system, unreadable, by: "ana", because: "junk")
    == Ok(Nil)
  assert listing.pending(world.system) == []
  assert system.retry(world.system, unreadable) == Error(NotParked(unreadable))
  assert listing.perform(world.system, unreadable) == Stale
}

/// The same world's state machines, on a backend whose places and tracks can be
/// moved only by a person's skip, in one operation; and if
/// `skip_fails`, not even by that.
fn only_skips(world: World, skip_fails: Bool) -> World {
  let inner = world.backend
  let failure = StoreDown("only a skip writes here")
  let backend =
    Backend(
      ..inner,
      advance: fn(_, _) { Error(failure) },
      keep_track: fn(_, _) { Error(failure) },
      pass_over: fn(work, track, owed) {
        case skip_fails {
          True -> Error(failure)
          False -> inner.pass_over(work, track, owed)
        }
      },
    )
  on(world.rig, world.plan, backend, world.clock, world_max_attempts)
}

fn a_skip_moves_the_place_and_records_who_and_why_in_one_operation(rig: Rig) {
  let world = world(rig, 1, [#("t1", 60), #("t1", 7)])
  let work = fact("picky", "t1", 1)
  let assert Parked(_) = listing.perform(world.system, work)
  // A skip that fails leaves everything as it was: parked, held.
  let failing = only_skips(world, True)
  let assert Error(system.Unrecorded(_)) =
    system.skip(failing.system, work, by: "ana", because: "a test amount")
  assert listing.parked(world.system) |> list.map(fn(one) { one.work })
    == [work]
  assert listing.skipped(world.system) == []
  assert heard_by(world, "picky") == []
  // A skip is one operation: it needs no other write of the store.
  let skipping = only_skips(world, False)
  assert system.skip(skipping.system, work, by: "ana", because: "too much")
    == Ok(Nil)
  assert listing.parked(world.system) == []
  let assert [SkippedWork(work: skipped, by: "ana", because: "too much", ..)] =
    listing.skipped(world.system)
  assert skipped == work
  assert heard_by(world, "picky") == [fact("picky", "t1", 2)]
}

fn a_timer_skip_spends_it_in_the_same_operation(rig: Rig) {
  let world = world(rig, 1, [])
  let unreadable = arm(world, "garbage")
  let assert Parked(_) = listing.perform(world.system, unreadable)
  let skipping = only_skips(world, False)
  assert system.skip(skipping.system, unreadable, by: "ana", because: "junk")
    == Ok(Nil)
  assert listing.pending(world.system) == []
  assert listing.perform(world.system, unreadable) == Stale
}
