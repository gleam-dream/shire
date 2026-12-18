//// One command's turn, on every backend.

import gleam/dict
import gleam/list
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire.{
  Applied, Conflict, Crashed, NotWritten, Refused, Unavailable, Undecodable,
}
import shire/backend.{
  type Backend, Armed, Disarmed, Fact, Line, Tell, Timer, WasApplied, WasRefused,
}
import shire/contract
import shire/memory
import shire/storage.{type Storage, LoadFailed, SaveFailed, Storage, Unreadable}
import shire/system.{type StateMachine}
import shire/work
import shire_conformance/flow/numbers
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/holds
import shire_conformance/support/ledger
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads
import shire_conformance/support/tabs.{
  type Change, type Command, type Refusal, type Tab, Add, AlreadyOpen, Boom,
  Close, Explode, NotOpen, NotPositive, Open, Tab,
}

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_command_is_applied),
    scenario.of(a_refusal_is_recorded),
    scenario.of(a_duplicate_of_an_applied_command_runs_nothing),
    scenario.of(a_duplicate_of_a_refused_command_answers_the_same_refusal),
    scenario.of(an_id_used_for_other_content_is_a_conflict),
    scenario.of(a_crash_writes_nothing),
    scenario.of(a_failed_save_writes_nothing),
    scenario.of(a_failed_load_writes_nothing),
    scenario.of(effects_are_written_with_the_id_that_caused_them),
    scenario.of(a_timer_is_armed_replaced_and_disarmed),
    scenario.of(a_timer_command_that_comes_late_changes_nothing),
    scenario.of(a_command_sent_answers_what_an_asker_would_hear),
    scenario.of(read_sees_what_send_applied),
    scenario.of(two_partitions_do_not_see_each_other),
    scenario.of(two_state_machines_on_one_backend_are_isolated),
    scenario.of(
      a_turn_that_announces_a_topic_of_another_state_machine_writes_nothing,
    ),
    scenario.of(the_answer_sees_the_state_the_changes_lead_to),
  ]
}

fn t0() -> Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

type Started {
  Started(
    rig: Rig,
    tabs: StateMachine(Tab, Command, tabs.Timer, Nil, Refusal, Origin),
    backend: Backend,
    clock: memory.Clock,
  )
}

fn start_with(rig: Rig, storage: Storage(Tab, Command, Change)) -> Started {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", storage))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let assert Ok(system) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(system, handle)
  Started(rig, tabs, backend, clock)
}

fn start(rig: Rig) -> Started {
  start_with(rig, tab_store(rig))
}

fn tab_store(rig: Rig) -> Storage(Tab, Command, Change) {
  rig.storage(rig, fn(_) { tabs.initial() })
}

fn id(text: String) -> contract.Id {
  contract.id(text)
}

/// The root a direct command `text` sent to t1 of tabs names.
fn root(text: String) -> work.Root {
  work.Root(contract.name("tabs"), t1(), id(text))
}

fn t1() -> contract.Partition {
  contract.partition("t1")
}

fn snapshot(started: Started, partition: String) -> memory.Snapshot {
  let assert Ok(snapshot) =
    rig.snapshot(
      started.rig,
      of: started.backend,
      state_machine: contract.name("tabs"),
      partition: contract.partition(partition),
    )
  snapshot
}

fn outcomes(
  snapshot: memory.Snapshot,
) -> List(#(contract.Id, backend.Outcome)) {
  // The commands' records: a signal's records no outcome.
  list.filter_map(snapshot.recorded, fn(record) {
    case record {
      backend.Decided(id:, outcome:, ..) -> Ok(#(id, outcome))
      backend.Noted(..) -> Error(Nil)
    }
  })
}

fn read(started: Started, partition: String) -> Tab {
  let assert Ok(tab) = reads.state(started.tabs, contract.partition(partition))
  tab
}

/// The same storage, whose save writes and then fails.
fn failing_save(
  inner: Storage(Tab, Command, Change),
) -> Storage(Tab, Command, Change) {
  Storage(..inner, save: fn(turn, changed) {
    let assert Ok(Nil) = inner.save(turn, changed)
    Error(SaveFailed("the disk is full"))
  })
}

/// The same storage, whose save writes and then crashes.
fn crashing_save(
  inner: Storage(Tab, Command, Change),
) -> Storage(Tab, Command, Change) {
  Storage(..inner, save: fn(turn, changed) {
    let assert Ok(Nil) = inner.save(turn, changed)
    panic as "save crashed"
  })
}

fn failing_load(
  rig: Rig,
  error: storage.LoadError,
) -> Storage(Tab, Command, Change) {
  Storage(..tab_store(rig), load: fn(_, _) { Error(error) })
}

fn a_command_is_applied(rig: Rig) {
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert read(started, "t1") == Tab(open: True, total: 0)
  assert outcomes(snapshot(started, "t1")) == [#(id("c1"), WasApplied(""))]
}

fn a_refusal_is_recorded(rig: Rig) {
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c2"), origin.a_test(), Open("t1"))
    == Refused(AlreadyOpen)
  assert outcomes(snapshot(started, "t1"))
    == [#(id("c1"), WasApplied("")), #(id("c2"), WasRefused("already-open"))]
}

fn a_duplicate_of_an_applied_command_runs_nothing(rig: Rig) {
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t1", 5))
    == Applied(Nil)
  let before = snapshot(started, "t1")
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t1", 5))
    == Applied(Nil)
  assert snapshot(started, "t1") == before
  assert read(started, "t1") == Tab(open: True, total: 5)
}

fn a_duplicate_of_a_refused_command_answers_the_same_refusal(rig: Rig) {
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t1", -1))
    == Refused(NotPositive(-1))
  let before = snapshot(started, "t1")
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t1", -1))
    == Refused(NotPositive(-1))
  assert snapshot(started, "t1") == before
}

fn an_id_used_for_other_content_is_a_conflict(rig: Rig) {
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t1", 5))
    == Applied(Nil)
  let before = snapshot(started, "t1")
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t1", 6))
    == Conflict
  assert snapshot(started, "t1") == before
  assert read(started, "t1") == Tab(open: True, total: 5)
}

fn a_crash_writes_nothing(rig: Rig) {
  let started = start_with(rig, crashing_save(tab_store(rig)))
  // The first turn crashes in its save: nothing of it stays.
  let assert NotWritten(Crashed(_)) =
    system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
  assert snapshot(started, "t1") == memory.Snapshot([], [], [])
  assert read(started, "t1") == tabs.initial()

  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t1", 5))
    == Applied(Nil)
  let before = snapshot(started, "t1")
  let state = read(started, "t1")
  let assert NotWritten(Crashed(_)) =
    system.send(started.tabs, id("c3"), origin.a_test(), Boom("t1"))
  let assert NotWritten(Crashed(_)) =
    system.send(started.tabs, id("c4"), origin.a_test(), Explode("t1"))
  assert snapshot(started, "t1") == before
  assert read(started, "t1") == state
  // The partition is not left locked.
  assert system.send(started.tabs, id("c5"), origin.a_test(), Add("t1", 1))
    == Applied(Nil)
}

fn a_failed_save_writes_nothing(rig: Rig) {
  let started = start_with(rig, failing_save(tab_store(rig)))
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == NotWritten(Unavailable)
  assert snapshot(started, "t1") == memory.Snapshot([], [], [])
  assert read(started, "t1") == tabs.initial()
}

fn a_failed_load_writes_nothing(rig: Rig) {
  let started = start_with(rig, failing_load(rig, Unreadable("a bad row")))
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == NotWritten(Undecodable("a bad row"))
  assert snapshot(started, "t1") == memory.Snapshot([], [], [])
  let started = start_with(rig, failing_load(rig, LoadFailed("no answer")))
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == NotWritten(Unavailable)
  assert snapshot(started, "t1") == memory.Snapshot([], [], [])
}

fn effects_are_written_with_the_id_that_caused_them(rig: Rig) {
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t1", 5))
    == Applied(Nil)
  let snapshot = snapshot(started, "t1")
  assert snapshot.lines
    == [
      #(
        Line(
          cause: id("c2"),
          message: Tell(
            to: contract.name("ledger"),
            partition: contract.partition("book"),
            body: "t1",
          ),
        ),
        work.Chain(root("c2"), 1),
      ),
      #(
        Line(
          cause: id("c2"),
          message: Fact(of: contract.name("tabs"), kind: "added", body: "t1|5"),
        ),
        work.Chain(root("c2"), 1),
      ),
    ]
  assert snapshot.timers
    == [
      Timer(
        signal: "remind|t1",
        due: timestamp.add(t0(), duration.hours(1)),
        generation: 1,
        status: Armed,
        chain: work.Chain(root("c2"), 0),
      ),
    ]
}

fn a_timer_is_armed_replaced_and_disarmed(rig: Rig) {
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  // Disarming a signal that was never armed does nothing.
  assert system.send(started.tabs, id("c2"), origin.a_test(), Close("t1"))
    == Applied(Nil)
  assert snapshot(started, "t1").timers == []
  assert system.send(started.tabs, id("c3"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c4"), origin.a_test(), Add("t1", 5))
    == Applied(Nil)
  memory.advance(started.clock, by: duration.minutes(10))
  assert system.send(started.tabs, id("c5"), origin.a_test(), Add("t1", 2))
    == Applied(Nil)
  let later = timestamp.add(t0(), duration.minutes(70))
  // Armed again by its command: the same timer, due later, a second
  // instance.
  assert snapshot(started, "t1").timers
    == [
      Timer("remind|t1", later, 2, Armed, work.Chain(root("c5"), 0)),
    ]
  assert system.send(started.tabs, id("c6"), origin.a_test(), Close("t1"))
    == Applied(Nil)
  let snapshot = snapshot(started, "t1")
  assert snapshot.timers
    == [
      Timer("remind|t1", later, 2, Disarmed, work.Chain(root("c5"), 0)),
    ]
}

fn a_timer_command_that_comes_late_changes_nothing(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(holds.definition(rig.storage(rig, fn(_) { holds.initial() })))
  let assert Ok(system) = system.start(plan, on: backend)
  let assert Ok(limits) = system.get(system, handle)
  assert system.send(
      limits,
      id("c1"),
      origin.a_test(),
      holds.SetLimit("a", 100),
    )
    == Applied(holds.Done)
  let assert Ok(before) = reads.state(limits, contract.partition("a"))
  assert system.send(limits, id("c2"), origin.a_test(), holds.Expire("a", "h1"))
    == Applied(holds.Done)
  assert reads.state(limits, contract.partition("a")) == Ok(before)
  let assert Ok(snapshot) =
    rig.snapshot(
      rig,
      of: backend,
      state_machine: holds.name(),
      partition: contract.partition("a"),
    )
  assert snapshot.lines == []
  assert snapshot.timers == []
}

fn a_command_sent_answers_what_an_asker_would_hear(rig: Rig) {
  // The same rules answer an ask and a surface: the sender hears the
  // typed answer, and no line is written for an answer nobody asked for.
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(holds.definition(rig.storage(rig, fn(_) { holds.initial() })))
  let assert Ok(system) = system.start(plan, on: backend)
  let assert Ok(limits) = system.get(system, handle)
  assert system.send(
      limits,
      id("c1"),
      origin.a_test(),
      holds.SetLimit("a", 100),
    )
    == Applied(holds.Done)
  assert system.send(
      limits,
      id("c2"),
      origin.a_test(),
      holds.Place("a", "h1", 10),
    )
    == Applied(holds.HoldPlaced("h1", 10))
  // The record keeps the answer: the same id answers the same again.
  assert system.send(
      limits,
      id("c2"),
      origin.a_test(),
      holds.Place("a", "h1", 10),
    )
    == Applied(holds.HoldPlaced("h1", 10))
  assert reads.state(limits, contract.partition("a"))
    == Ok(holds.State(100, dict.from_list([#("h1", holds.Held(10))])))
  let assert Ok(snapshot) =
    rig.snapshot(
      rig,
      of: backend,
      state_machine: holds.name(),
      partition: contract.partition("a"),
    )
  assert snapshot.lines == []
}

fn read_sees_what_send_applied(rig: Rig) {
  let started = start(rig)
  assert read(started, "t1") == tabs.initial()
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t1", 4))
    == Applied(Nil)
  assert read(started, "t1") == Tab(open: True, total: 4)
}

fn two_partitions_do_not_see_each_other(rig: Rig) {
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert read(started, "t2") == tabs.initial()
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t2", 5))
    == Refused(NotOpen)
  assert read(started, "t2") == tabs.initial()
  assert outcomes(snapshot(started, "t2"))
    == [#(id("c2"), WasRefused("not-open"))]
  assert outcomes(snapshot(started, "t1")) == [#(id("c1"), WasApplied(""))]
}

fn two_state_machines_on_one_backend_are_isolated(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, a) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "a",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let #(plan, b) =
    system.add(
      plan,
      tabs.definition("b", rig.storage(rig, fn(_) { tabs.initial() })),
    )
  let assert Ok(system) = system.start(plan, on: backend)
  let assert Ok(a) = system.get(system, a)
  let assert Ok(b) = system.get(system, b)
  assert system.send(a, id("c1"), origin.a_test(), Open("t1")) == Applied(Nil)
  // The same id in the other state machine is neither a duplicate nor a
  // conflict, and the other state machine's state is its own.
  assert system.send(b, id("c1"), origin.a_test(), Add("t1", 5))
    == Refused(NotOpen)
  assert reads.state(b, t1()) == Ok(tabs.initial())
  assert reads.state(a, t1()) == Ok(Tab(open: True, total: 0))
}

fn a_turn_that_announces_a_topic_of_another_state_machine_writes_nothing(
  rig: Rig,
) {
  // The tab's rules announce the topic of the state machine named "tabs"; under
  // another name, that topic is not this state machine's to announce.
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "elsewhere",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(elsewhere) = system.get(started, handle)
  assert system.send(elsewhere, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  let assert Ok(before) =
    rig.snapshot(
      rig,
      of: backend,
      state_machine: contract.name("elsewhere"),
      partition: t1(),
    )
  let assert NotWritten(Crashed(_)) =
    system.send(elsewhere, id("c2"), origin.a_test(), Add("t1", 5))
  assert rig.snapshot(
      rig,
      of: backend,
      state_machine: contract.name("elsewhere"),
      partition: t1(),
    )
    == Ok(before)
}

fn the_answer_sees_the_state_the_changes_lead_to(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      numbers.definition(rig.storage(rig, fn(_) { numbers.initial() })),
    )
  let assert Ok(system) = system.start(plan, on: backend)
  let assert Ok(numbers) = system.get(system, handle)
  let take = fn(key, order) {
    system.send(numbers, id(key), origin.a_test(), numbers.Take("s", order))
  }
  assert take("t1", "o1") == Applied(numbers.Number(1))
  assert take("t2", "o2") == Applied(numbers.Number(2))
  // Taken again under a new id: nothing changes, and the answer says the
  // number the order holds, read from the state.
  let assert Ok(before) = reads.state(numbers, contract.partition("s"))
  assert take("t3", "o1") == Applied(numbers.Number(1))
  assert reads.state(numbers, contract.partition("s")) == Ok(before)
}
