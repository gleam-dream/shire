//// One command's turn, on every backend.

import canton.{
  Applied, Conflict, Crashed, Deferred, NotWritten, Refused, Unavailable,
  Undecodable,
}
import canton/backend.{
  type Backend, Armed, Disarmed, Fact, Line, Tell, Timer, WasApplied, WasRefused,
}
import canton/contract
import canton/memory
import canton/storage.{type Storage, LoadFailed, SaveFailed, Storage, Unreadable}
import canton/system.{type Context}
import canton/work
import flow/numbers
import gleam/dict
import gleam/list
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import support/holds
import support/origin.{type Origin}
import support/rig.{type Rig}
import support/tabs.{
  type Change, type Command, type Refusal, type Tab, Add, AlreadyOpen, Boom,
  Close, Explode, NotPositive, Open, Remind, Stray, Tab, Unstray,
}

fn t0() -> Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

type Started {
  Started(
    rig: Rig,
    tabs: Context(Tab, Command, Nil, Refusal, Origin),
    backend: Backend,
    clock: memory.Clock,
  )
}

fn start_with(rig: Rig, storage: Storage(Tab, Command, Change)) -> Started {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, handle) =
    system.system(origins: origin.codec())
    |> system.add(tabs.definition("tabs", storage))
  let assert Ok(system) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(system, handle)
  Started(rig, tabs, backend, clock)
}

fn start(rig: Rig) -> Started {
  start_with(rig, tab_store(rig))
}

fn tab_store(rig: Rig) -> Storage(Tab, Command, Change) {
  rig.storage(rig, tabs.initial(), tabs.decider())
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
      context: contract.name("tabs"),
      partition: contract.partition(partition),
    )
  snapshot
}

fn outcomes(
  snapshot: memory.Snapshot,
) -> List(#(contract.Id, backend.Outcome)) {
  list.map(snapshot.recorded, fn(record) { #(record.id, record.outcome) })
}

fn read(started: Started, partition: String) -> Tab {
  let assert Ok(tab) = system.read(started.tabs, contract.partition(partition))
  tab
}

/// The same storage, whose save writes and then fails.
fn failing_save(
  inner: Storage(Tab, Command, Change),
) -> Storage(Tab, Command, Change) {
  Storage(..inner, save: fn(turn, state, changes) {
    let assert Ok(Nil) = inner.save(turn, state, changes)
    Error(SaveFailed("the disk is full"))
  })
}

/// The same storage, whose save writes and then crashes.
fn crashing_save(
  inner: Storage(Tab, Command, Change),
) -> Storage(Tab, Command, Change) {
  Storage(..inner, save: fn(turn, state, changes) {
    let assert Ok(Nil) = inner.save(turn, state, changes)
    panic as "save crashed"
  })
}

fn failing_load(
  rig: Rig,
  error: storage.LoadError,
) -> Storage(Tab, Command, Change) {
  Storage(..tab_store(rig), load: fn(_, _) { Error(error) })
}

pub fn a_command_is_applied_test() {
  use rig <- rig.each()
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert read(started, "t1") == Tab(open: True, total: 0)
  assert outcomes(snapshot(started, "t1")) == [#(id("c1"), WasApplied(""))]
}

pub fn a_refusal_is_recorded_test() {
  use rig <- rig.each()
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c2"), origin.a_test(), Open("t1"))
    == Refused(AlreadyOpen)
  assert outcomes(snapshot(started, "t1"))
    == [#(id("c1"), WasApplied("")), #(id("c2"), WasRefused("already-open"))]
}

pub fn a_duplicate_of_an_applied_command_runs_nothing_test() {
  use rig <- rig.each()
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

pub fn a_duplicate_of_a_refused_command_answers_the_same_refusal_test() {
  use rig <- rig.each()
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

pub fn an_id_used_for_other_content_is_a_conflict_test() {
  use rig <- rig.each()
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

pub fn a_deferred_command_writes_nothing_and_is_decided_later_test() {
  use rig <- rig.each()
  let started = start(rig)
  let assert NotWritten(Deferred(_)) =
    system.send(started.tabs, id("c1"), origin.a_test(), Add("t1", 5))
  assert snapshot(started, "t1") == memory.Snapshot([], [], [])
  assert system.send(started.tabs, id("c2"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Add("t1", 5))
    == Applied(Nil)
  assert read(started, "t1") == Tab(open: True, total: 5)
}

pub fn a_crash_writes_nothing_test() {
  use rig <- rig.each()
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

pub fn a_failed_save_writes_nothing_test() {
  use rig <- rig.each()
  let started = start_with(rig, failing_save(tab_store(rig)))
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == NotWritten(Unavailable)
  assert snapshot(started, "t1") == memory.Snapshot([], [], [])
  assert read(started, "t1") == tabs.initial()
}

pub fn a_failed_load_writes_nothing_test() {
  use rig <- rig.each()
  let started = start_with(rig, failing_load(rig, Unreadable("a bad row")))
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == NotWritten(Undecodable("a bad row"))
  assert snapshot(started, "t1") == memory.Snapshot([], [], [])
  let started = start_with(rig, failing_load(rig, LoadFailed("no answer")))
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == NotWritten(Unavailable)
  assert snapshot(started, "t1") == memory.Snapshot([], [], [])
}

pub fn effects_are_written_with_the_id_that_caused_them_test() {
  use rig <- rig.each()
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t1", 5))
    == Applied(Nil)
  let snapshot = snapshot(started, "t1")
  assert snapshot.lines
    == [
      Line(
        cause: id("c2"),
        message: Tell(
          to: contract.name("ledger"),
          version: 3,
          partition: contract.partition("book"),
          body: "t1",
        ),
      ),
      Line(
        cause: id("c2"),
        message: Fact(
          of: contract.name("tabs"),
          kind: "added",
          version: 1,
          about: t1(),
          body: "t1|5",
        ),
      ),
    ]
  assert snapshot.timers
    == [
      Timer(
        command: "remind|t1",
        due: timestamp.add(t0(), duration.hours(1)),
        generation: 1,
        status: Armed,
        root: root("c2"),
      ),
    ]
}

pub fn a_timer_is_armed_replaced_and_disarmed_test() {
  use rig <- rig.each()
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  // Disarming a command that was never armed does nothing.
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
      Timer("remind|t1", later, 2, Armed, root("c5")),
    ]
  assert system.send(started.tabs, id("c6"), origin.a_test(), Close("t1"))
    == Applied(Nil)
  let snapshot = snapshot(started, "t1")
  assert snapshot.timers
    == [
      Timer("remind|t1", later, 2, Disarmed, root("c5")),
    ]
}

pub fn a_timer_command_that_comes_late_changes_nothing_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, handle) =
    system.system(origins: origin.codec())
    |> system.add(
      holds.definition(rig.storage(rig, holds.initial(), holds.decider())),
    )
  let assert Ok(system) = system.start(plan, on: backend)
  let assert Ok(limits) = system.get(system, handle)
  assert system.send(
      limits,
      id("c1"),
      origin.a_test(),
      holds.SetLimit("a", 100),
    )
    == Applied(holds.Done)
  let assert Ok(before) = system.read(limits, contract.partition("a"))
  assert system.send(limits, id("c2"), origin.a_test(), holds.Expire("a", "h1"))
    == Applied(holds.Done)
  assert system.read(limits, contract.partition("a")) == Ok(before)
  let assert Ok(snapshot) =
    rig.snapshot(
      rig,
      of: backend,
      context: holds.name(),
      partition: contract.partition("a"),
    )
  assert snapshot.lines == []
  assert snapshot.timers == []
}

pub fn a_command_sent_answers_what_an_asker_would_hear_test() {
  use rig <- rig.each()
  // The same rules answer an ask and a surface: the sender hears the
  // typed answer, and no line is written for an answer nobody asked for.
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, handle) =
    system.system(origins: origin.codec())
    |> system.add(
      holds.definition(rig.storage(rig, holds.initial(), holds.decider())),
    )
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
  assert system.read(limits, contract.partition("a"))
    == Ok(holds.State(100, dict.from_list([#("h1", holds.Held(10))])))
  let assert Ok(snapshot) =
    rig.snapshot(
      rig,
      of: backend,
      context: holds.name(),
      partition: contract.partition("a"),
    )
  assert snapshot.lines == []
}

pub fn a_timer_cannot_fire_in_another_partition_test() {
  use rig <- rig.each()
  let started = start(rig)
  let assert NotWritten(Crashed(_)) =
    system.send(started.tabs, id("c1"), origin.a_test(), Stray("t1", "t2"))
  let assert NotWritten(Crashed(_)) =
    system.send(started.tabs, id("c2"), origin.a_test(), Unstray("t1", "t2"))
  assert snapshot(started, "t1") == memory.Snapshot([], [], [])
}

pub fn read_sees_what_send_applied_test() {
  use rig <- rig.each()
  let started = start(rig)
  assert read(started, "t1") == tabs.initial()
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert system.send(started.tabs, id("c2"), origin.a_test(), Add("t1", 4))
    == Applied(Nil)
  assert system.send(started.tabs, id("c3"), origin.a_test(), Remind("t1"))
    == Applied(Nil)
  assert read(started, "t1") == Tab(open: True, total: 4)
}

pub fn two_partitions_do_not_see_each_other_test() {
  use rig <- rig.each()
  let started = start(rig)
  assert system.send(started.tabs, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  assert read(started, "t2") == tabs.initial()
  let assert NotWritten(Deferred(_)) =
    system.send(started.tabs, id("c2"), origin.a_test(), Add("t2", 5))
  assert snapshot(started, "t2") == memory.Snapshot([], [], [])
}

pub fn two_contexts_on_one_backend_are_isolated_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, a) =
    system.system(origins: origin.codec())
    |> system.add(tabs.definition(
      "a",
      rig.storage(rig, tabs.initial(), tabs.decider()),
    ))
  let #(plan, b) =
    system.add(
      plan,
      tabs.definition("b", rig.storage(rig, tabs.initial(), tabs.decider())),
    )
  let assert Ok(system) = system.start(plan, on: backend)
  let assert Ok(a) = system.get(system, a)
  let assert Ok(b) = system.get(system, b)
  assert system.send(a, id("c1"), origin.a_test(), Open("t1")) == Applied(Nil)
  // The same id in the other context is neither a duplicate nor a
  // conflict, and the other context's state is its own.
  let assert NotWritten(Deferred(_)) =
    system.send(b, id("c1"), origin.a_test(), Add("t1", 5))
  assert system.read(b, t1()) == Ok(tabs.initial())
  assert system.read(a, t1()) == Ok(Tab(open: True, total: 0))
}

pub fn a_turn_that_announces_a_topic_of_another_context_writes_nothing_test() {
  use rig <- rig.each()
  // The tab's rules announce the topic of the context named "tabs"; under
  // another name, that topic is not this context's to announce.
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, handle) =
    system.system(origins: origin.codec())
    |> system.add(tabs.definition(
      "elsewhere",
      rig.storage(rig, tabs.initial(), tabs.decider()),
    ))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(elsewhere) = system.get(started, handle)
  assert system.send(elsewhere, id("c1"), origin.a_test(), Open("t1"))
    == Applied(Nil)
  let assert Ok(before) =
    rig.snapshot(
      rig,
      of: backend,
      context: contract.name("elsewhere"),
      partition: t1(),
    )
  let assert NotWritten(Crashed(_)) =
    system.send(elsewhere, id("c2"), origin.a_test(), Add("t1", 5))
  assert rig.snapshot(
      rig,
      of: backend,
      context: contract.name("elsewhere"),
      partition: t1(),
    )
    == Ok(before)
}

pub fn the_answer_sees_the_state_the_changes_lead_to_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, handle) =
    system.system(origins: origin.codec())
    |> system.add(
      numbers.definition(rig.storage(rig, numbers.initial(), numbers.decider())),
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
  let assert Ok(before) = system.read(numbers, contract.partition("s"))
  assert take("t3", "o1") == Applied(numbers.Number(1))
  assert system.read(numbers, contract.partition("s")) == Ok(before)
}
