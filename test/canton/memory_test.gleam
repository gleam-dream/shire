//// The memory backend through the port, with no context above it.

import canton/backend.{
  type Ending, type Session, Arm, Armed, Commit, Disarm, Disarmed, Line, Record,
  Rollback, Tell, Timer, TurnCrashed, WasApplied, WasRefused,
}
import canton/contract
import canton/memory
import canton/storage.{For, Whole}
import gleam/dict
import gleam/dynamic
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import support/holds

fn start() -> timestamp.Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

fn tabs() {
  contract.name("tabs")
}

fn t1() {
  contract.partition("t1")
}

fn record(id: String, outcome) {
  Record(id: contract.id(id), digest: "d-" <> id, outcome:)
}

fn run(
  backend: backend.Backend,
  work: fn(Session) -> Ending,
) -> Result(dynamic.Dynamic, backend.Failure) {
  backend.turn(tabs(), t1(), fn(session) { #(work(session), dynamic.nil()) })
}

fn snapshot(backend) -> memory.Snapshot {
  let assert Ok(snapshot) =
    memory.snapshot(of: backend, context: tabs(), partition: t1())
  snapshot
}

pub fn a_manual_clock_moves_only_when_told_test() {
  let clock = memory.clock(at: start())
  let backend = memory.backend(clock)
  assert backend.now() == start()
  memory.advance(clock, by: duration.minutes(5))
  assert backend.now() == timestamp.add(start(), duration.minutes(5))
  memory.set(clock, to: start())
  assert memory.now(clock) == start()
}

pub fn a_committed_turn_writes_its_record_lines_and_timers_test() {
  let backend = memory.backend(memory.clock(at: start()))
  let due = timestamp.add(start(), duration.hours(1))
  let line =
    Line(
      cause: contract.id("c1"),
      message: Tell(
        to: contract.name("other"),
        version: 1,
        partition: contract.partition("p"),
        body: "hello",
      ),
    )
  let assert Ok(_) =
    run(backend, fn(session) {
      assert session.recorded(contract.id("c1")) == Ok(None)
      Commit(record: record("c1", WasApplied), lines: [line], timers: [
        Arm(key: "remind", due:, body: "remind|t1", cause: contract.id("c1")),
      ])
    })
  assert snapshot(backend)
    == memory.Snapshot(
      recorded: [record("c1", WasApplied)],
      lines: [line],
      timers: [
        Timer(
          key: "remind",
          due:,
          body: "remind|t1",
          cause: contract.id("c1"),
          status: Armed,
        ),
      ],
    )
  let assert Ok(_) =
    run(backend, fn(session) {
      assert session.recorded(contract.id("c1"))
        == Ok(Some(record("c1", WasApplied)))
      Commit(record: record("c2", WasRefused("no")), lines: [], timers: [])
    })
  assert snapshot(backend).recorded
    == [record("c1", WasApplied), record("c2", WasRefused("no"))]
}

pub fn arming_a_key_again_replaces_it_and_disarming_marks_it_test() {
  let backend = memory.backend(memory.clock(at: start()))
  let early = timestamp.add(start(), duration.minutes(1))
  let late = timestamp.add(start(), duration.minutes(9))
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(record: record("c1", WasApplied), lines: [], timers: [
        Arm(key: "k", due: early, body: "a", cause: contract.id("c1")),
        Disarm(key: "unknown"),
      ])
    })
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(record: record("c2", WasApplied), lines: [], timers: [
        Arm(key: "k", due: late, body: "b", cause: contract.id("c2")),
      ])
    })
  assert snapshot(backend).timers
    == [Timer("k", late, "b", contract.id("c2"), Armed)]
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(record: record("c3", WasApplied), lines: [], timers: [
        Disarm(key: "k"),
      ])
    })
  assert snapshot(backend).timers
    == [Timer("k", late, "b", contract.id("c2"), Disarmed)]
}

pub fn a_rolled_back_turn_writes_nothing_test() {
  let backend = memory.backend(memory.clock(at: start()))
  let store = memory.storage(holds.initial(), holds.decider())
  let assert Ok(_) =
    run(backend, fn(session) {
      let turn = storage.open(tabs(), t1(), session.native, True)
      let assert Ok(Nil) =
        store.save(turn, holds.initial(), [holds.LimitSet(50)])
      Rollback
    })
  assert snapshot(backend) == memory.Snapshot([], [], [])
  let assert Ok(state) =
    store.load(
      storage.open(tabs(), t1(), backend.query(tabs(), t1()), False),
      Whole,
    )
  assert state == holds.initial()
}

pub fn a_turn_that_crashes_writes_nothing_and_lets_the_partition_go_test() {
  let backend = memory.backend(memory.clock(at: start()))
  let store = memory.storage(holds.initial(), holds.decider())
  let assert Error(TurnCrashed(_)) =
    run(backend, fn(session) {
      let turn = storage.open(tabs(), t1(), session.native, True)
      let assert Ok(Nil) =
        store.save(turn, holds.initial(), [holds.LimitSet(50)])
      panic as "a defect"
    })
  assert snapshot(backend) == memory.Snapshot([], [], [])
  // The partition is free again.
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(record: record("c1", WasApplied), lines: [], timers: [])
    })
}

pub fn the_memory_storage_keeps_states_as_values_test() {
  let backend = memory.backend(memory.clock(at: start()))
  let store = memory.storage(holds.initial(), holds.decider())
  let assert Ok(_) =
    run(backend, fn(session) {
      let turn = storage.open(tabs(), t1(), session.native, True)
      let assert Ok(loaded) = store.load(turn, For(holds.SetLimit("t1", 70)))
      assert loaded == holds.initial()
      let assert Ok(Nil) =
        store.save(turn, loaded, [holds.LimitSet(70), holds.Placed("h1", 20)])
      // The turn reads its own writes.
      let assert Ok(seen) = store.load(turn, Whole)
      assert holds.available(seen) == 50
      Commit(record: record("c1", WasApplied), lines: [], timers: [])
    })
  let query = storage.open(tabs(), t1(), backend.query(tabs(), t1()), False)
  let assert Ok(state) = store.load(query, Whole)
  assert state == holds.State(70, dict.from_list([#("h1", holds.Held(20))]))
  // A query cannot save.
  let assert Error(storage.SaveFailed(_)) = store.save(query, state, [])
  // Another partition does not see it.
  let other =
    storage.open(
      tabs(),
      contract.partition("t2"),
      backend.query(tabs(), contract.partition("t2")),
      False,
    )
  assert store.load(other, Whole) == Ok(holds.initial())
}

pub fn a_snapshot_is_only_of_a_memory_backend_test() {
  let not_memory =
    backend.Backend(
      ..memory.backend(memory.clock(at: start())),
      native: dynamic.nil(),
    )
  assert memory.snapshot(of: not_memory, context: tabs(), partition: t1())
    == Error(memory.NotMemory)
}
