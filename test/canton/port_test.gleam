//// The backend port, with no context above it: the same tests on every
//// backend.

import canton/backend.{
  type Ending, type Reading, type Session, Arm, Armed, Commit, Disarm, Disarmed,
  Fired, Line, Reading, Record, Rollback, Spend, Tell, Timer, TurnCrashed,
  WasApplied, WasRefused,
}
import canton/contract
import canton/memory
import canton/storage.{For, Whole}
import canton/work.{
  type LineId, Deliver, Fire, LineId, Open, Parked, TimerId, Track,
}
import gleam/dict
import gleam/dynamic
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import support/holds
import support/rig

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
  Record(
    id: contract.id(id),
    digest: "d-" <> id,
    outcome:,
    source: backend.Direct("origin of " <> id),
  )
}

/// The root a commit of `record(id, _)` in `partition` of tabs names.
fn root(partition: String, id: String) -> work.Root {
  work.Root(tabs(), contract.partition(partition), contract.id(id))
}

/// What a turn of the holds decided: `changes` from `before`.
fn changed(
  before: holds.State,
  changes: List(holds.Change),
) -> storage.Changed(holds.State, holds.Change) {
  storage.Changed(
    before:,
    changes:,
    after: list.fold(changes, before, holds.evolve),
  )
}

fn run(
  backend: backend.Backend,
  work: fn(Session) -> Ending,
) -> Result(dynamic.Dynamic, backend.Failure) {
  backend.turn(tabs(), t1(), fn(session) { #(work(session), dynamic.nil()) })
}

fn snapshot(rig: rig.Rig, backend) -> memory.Snapshot {
  let assert Ok(snapshot) =
    rig.snapshot(rig, of: backend, context: tabs(), partition: t1())
  snapshot
}

pub fn a_committed_turn_writes_its_record_lines_and_timers_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: start()))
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
      Commit(record: record("c1", WasApplied("")), lines: [line], timers: [
        Arm(command: "remind|t1", due:),
      ])
    })
  assert snapshot(rig, backend)
    == memory.Snapshot(
      recorded: [record("c1", WasApplied(""))],
      lines: [line],
      timers: [
        Timer(
          command: "remind|t1",
          due:,
          generation: 1,
          status: Armed,
          root: root("t1", "c1"),
        ),
      ],
    )
  let assert Ok(_) =
    run(backend, fn(session) {
      assert session.recorded(contract.id("c1"))
        == Ok(Some(record("c1", WasApplied(""))))
      Commit(record: record("c2", WasRefused("no")), lines: [], timers: [])
    })
  assert snapshot(rig, backend).recorded
    == [record("c1", WasApplied("")), record("c2", WasRefused("no"))]
}

pub fn an_id_is_recorded_per_partition_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: start()))
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(record: record("c1", WasApplied("")), lines: [], timers: [])
    })
  let assert Ok(_) =
    backend.turn(tabs(), contract.partition("t2"), fn(session) {
      assert session.recorded(contract.id("c1")) == Ok(None)
      #(
        Commit(record: record("c1", WasRefused("no")), lines: [], timers: []),
        dynamic.nil(),
      )
    })
  assert backend.recorded(tabs(), t1(), contract.id("c1"))
    == Ok(Some(record("c1", WasApplied(""))))
  assert backend.recorded(tabs(), contract.partition("t2"), contract.id("c1"))
    == Ok(Some(record("c1", WasRefused("no"))))
}

pub fn arming_a_command_again_replaces_it_and_disarming_marks_it_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: start()))
  let early = timestamp.add(start(), duration.minutes(1))
  let late = timestamp.add(start(), duration.minutes(9))
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(record: record("c1", WasApplied("")), lines: [], timers: [
        Arm(command: "a", due: early),
        Arm(command: "b", due: early),
        Disarm(command: "unknown"),
      ])
    })
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(record: record("c2", WasApplied("")), lines: [], timers: [
        Arm(command: "a", due: late),
      ])
    })
  // Two commands are two timers; the same command again is the same
  // timer, armed a second time.
  assert snapshot(rig, backend).timers
    == [
      Timer("a", late, 2, Armed, root("t1", "c2")),
      Timer("b", early, 1, Armed, root("t1", "c1")),
    ]
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(record: record("c3", WasApplied("")), lines: [], timers: [
        Disarm(command: "a"),
      ])
    })
  assert snapshot(rig, backend).timers
    == [
      Timer("a", late, 2, Disarmed, root("t1", "c2")),
      Timer("b", early, 1, Armed, root("t1", "c1")),
    ]
}

pub fn a_rolled_back_turn_writes_nothing_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: start()))
  let store = rig.storage(rig, holds.initial())
  let assert Ok(_) =
    run(backend, fn(session) {
      let turn = storage.open(tabs(), t1(), session.native, True)
      let assert Ok(Nil) =
        store.save(turn, changed(holds.initial(), [holds.LimitSet(50)]))
      Rollback
    })
  assert snapshot(rig, backend) == memory.Snapshot([], [], [])
  let assert Ok(state) =
    store.load(
      storage.open(tabs(), t1(), backend.query(tabs(), t1()), False),
      Whole,
    )
  assert state == holds.initial()
}

pub fn a_turn_that_crashes_writes_nothing_and_lets_the_partition_go_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: start()))
  let store = rig.storage(rig, holds.initial())
  let assert Error(TurnCrashed(_)) =
    run(backend, fn(session) {
      let turn = storage.open(tabs(), t1(), session.native, True)
      let assert Ok(Nil) =
        store.save(turn, changed(holds.initial(), [holds.LimitSet(50)]))
      panic as "a defect"
    })
  assert snapshot(rig, backend) == memory.Snapshot([], [], [])
  // The partition is free again.
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(record: record("c1", WasApplied("")), lines: [], timers: [])
    })
}

pub fn the_memory_storage_keeps_states_as_values_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: start()))
  let store = rig.storage(rig, holds.initial())
  let assert Ok(_) =
    run(backend, fn(session) {
      let turn = storage.open(tabs(), t1(), session.native, True)
      let assert Ok(loaded) = store.load(turn, For(holds.SetLimit("t1", 70)))
      assert loaded == holds.initial()
      let assert Ok(Nil) =
        store.save(
          turn,
          changed(loaded, [holds.LimitSet(70), holds.Placed("h1", 20)]),
        )
      // The turn reads its own writes.
      let assert Ok(seen) = store.load(turn, Whole)
      assert holds.available(seen) == 50
      Commit(record: record("c1", WasApplied("")), lines: [], timers: [])
    })
  let query = storage.open(tabs(), t1(), backend.query(tabs(), t1()), False)
  let assert Ok(state) = store.load(query, Whole)
  assert state == holds.State(70, dict.from_list([#("h1", holds.Held(20))]))
  // A query cannot save.
  let assert Error(storage.SaveFailed(_)) =
    store.save(query, changed(state, []))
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

// The port's reading side: line numbers, places, due timers and tracks.

fn fact(kind: String, body: String) -> backend.Message {
  backend.Fact(of: tabs(), kind:, version: 1, about: t1(), body:)
}

fn commit_lines(
  backend: backend.Backend,
  partition: contract.Partition,
  id: String,
  messages: List(backend.Message),
) -> Nil {
  let assert Ok(_) =
    backend.turn(tabs(), partition, fn(_) {
      #(
        Commit(
          record: record(id, WasApplied("")),
          lines: list.map(messages, Line(cause: contract.id(id), message: _)),
          timers: [],
        ),
        dynamic.nil(),
      )
    })
  Nil
}

fn line_id(partition: String, seq: Int) -> LineId {
  LineId(of: tabs(), partition: contract.partition(partition), seq:)
}

fn heads(backend: backend.Backend, reading: Reading) {
  let assert Ok(heads) = backend.heads(reading, None)
  list.map(heads, fn(head: backend.Head) { #(head.line.id, head.track) })
}

fn reading(reader: String, kinds: List(#(String, Int))) -> Reading {
  Reading(reader: contract.name(reader), source: tabs(), kinds:)
}

fn tell(to: String, body: String) -> backend.Message {
  Tell(to: contract.name(to), version: 1, partition: t1(), body:)
}

pub fn lines_are_numbered_in_their_partition_in_commit_order_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [fact("a", "1"), fact("b", "2")])
  commit_lines(backend, contract.partition("t2"), "c2", [fact("a", "3")])
  commit_lines(backend, t1(), "c3", [fact("a", "4")])
  let x = reading("x", [#("a", 1), #("b", 1)])
  let read = fn() {
    let assert Ok(heads) = backend.heads(x, None)
    list.map(heads, fn(head: backend.Head) {
      let assert backend.Fact(body:, ..) = head.line.message
      #(head.line.id, body)
    })
  }
  assert read() == [#(line_id("t1", 1), "1"), #(line_id("t2", 1), "3")]
  let assert Ok(Nil) = backend.advance(contract.name("x"), line_id("t1", 1))
  assert read() == [#(line_id("t1", 2), "2"), #(line_id("t2", 1), "3")]
  let assert Ok(Nil) = backend.advance(contract.name("x"), line_id("t1", 2))
  assert read() == [#(line_id("t1", 3), "4"), #(line_id("t2", 1), "3")]
}

pub fn a_reader_reads_from_its_own_place_and_never_moves_back_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [fact("a", "1"), fact("b", "2")])
  commit_lines(backend, contract.partition("t2"), "c2", [fact("a", "3")])
  commit_lines(backend, t1(), "c3", [fact("a", "4")])
  let x = reading("x", [#("a", 1)])
  let y = reading("y", [#("a", 1)])
  assert heads(backend, x)
    == [#(line_id("t1", 1), None), #(line_id("t2", 1), None)]
  let assert Ok(Nil) = backend.advance(contract.name("x"), line_id("t1", 1))
  // Line 2 is of a kind `x` does not read: its next is line 3.
  assert heads(backend, x)
    == [#(line_id("t1", 3), None), #(line_id("t2", 1), None)]
  // A place does not move back.
  let assert Ok(Nil) = backend.advance(contract.name("x"), line_id("t1", 3))
  let assert Ok(Nil) = backend.advance(contract.name("x"), line_id("t1", 1))
  assert heads(backend, x) == [#(line_id("t2", 1), None)]
  // Another reader keeps its own place, from the beginning.
  assert heads(backend, y)
    == [#(line_id("t1", 1), None), #(line_id("t2", 1), None)]
  // One partition only.
  let assert Ok([head]) = backend.heads(y, Some(contract.partition("t2")))
  assert head.line.id == line_id("t2", 1)
  // A reader that hears no fact kind reads none of them.
  assert heads(backend, reading("z", [])) == []
}

pub fn a_reader_reads_the_lines_addressed_to_it_and_no_others_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [
    tell("x", "1"),
    fact("a", "2"),
    tell("y", "3"),
    tell("x", "4"),
    tell("nowhere", "5"),
  ])
  assert heads(backend, reading("x", [])) == [#(line_id("t1", 1), None)]
  assert heads(backend, reading("y", [])) == [#(line_id("t1", 3), None)]
  assert heads(backend, reading("y", [#("a", 1)]))
    == [#(line_id("t1", 2), None)]
  let assert Ok(Nil) = backend.advance(contract.name("x"), line_id("t1", 1))
  assert heads(backend, reading("x", [])) == [#(line_id("t1", 4), None)]
  // Lines addressed to a context none of those given: nobody of them
  // reads it.
  let assert Ok(unread) =
    backend.unread(tabs(), [contract.name("x"), contract.name("y")])
  assert list.map(unread, fn(line) { line.id }) == [line_id("t1", 5)]
}

pub fn due_timers_are_those_armed_and_due_by_the_clock_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: start())
  let backend = rig.backend(rig, clock)
  let soon = timestamp.add(start(), duration.minutes(1))
  let later = timestamp.add(start(), duration.minutes(9))
  let assert Ok(_) =
    run(backend, fn(session) {
      assert session.timer("k") == Ok(None)
      Commit(record: record("c1", WasApplied("")), lines: [], timers: [
        Arm(command: "k", due: soon),
        Arm(command: "j", due: later),
        Arm(command: "off", due: soon),
        Disarm(command: "off"),
      ])
    })
  let assert Ok([]) = backend.due(tabs(), start())
  let k = TimerId(of: tabs(), partition: t1(), command: "k", generation: 1)
  assert backend.due(tabs(), soon)
    == Ok([backend.Due(timer: k, due: soon, track: None)])
  let assert Ok(_) =
    run(backend, fn(session) {
      let assert Ok(Some(Timer(command: "k", status: Armed, ..))) =
        session.timer("k")
      Rollback
    })
  // Spent as another instance: nothing. As its own: it no longer fires.
  let spend = fn(id, generation) {
    let assert Ok(_) =
      run(backend, fn(_) {
        Commit(record: record(id, WasApplied("")), lines: [], timers: [
          Spend(command: "k", generation:),
        ])
      })
    Nil
  }
  spend("f2", 2)
  let assert Ok([_]) = backend.due(tabs(), soon)
  spend("f1", 1)
  let assert Ok([]) = backend.due(tabs(), soon)
  let assert Ok([j]) = backend.due(tabs(), later)
  assert j.timer.command == "j"
  assert snapshot(rig, backend).timers
    |> list.map(fn(timer) { #(timer.command, timer.status) })
    == [#("j", Armed), #("k", Fired), #("off", Disarmed)]
}

pub fn tracks_are_kept_and_those_set_aside_listed_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: start()))
  let one = Deliver(contract.name("x"), line_id("t1", 1))
  let two = Fire(TimerId(tabs(), t1(), "k", 1))
  let open = Track(1, 1, Some(start()), Some(work.Conflict), Open)
  let parked =
    Track(3, 3, None, Some(work.Conflict), Parked(work.Conflict, start()))
  assert backend.track(one) == Ok(None)
  let assert Ok(Nil) = backend.keep_track(one, open)
  let assert Ok(Nil) = backend.keep_track(two, parked)
  assert backend.track(one) == Ok(Some(open))
  assert backend.set_aside() == Ok([#(two, parked)])
  let assert Ok(Nil) = backend.keep_track(two, open)
  assert backend.set_aside() == Ok([])
}

pub fn contents_are_every_partitions_lines_and_timers_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: start()))
  let due = timestamp.add(start(), duration.minutes(1))
  commit_lines(backend, contract.partition("t2"), "c1", [fact("a", "1")])
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("c2", WasApplied("")),
        lines: [Line(contract.id("c2"), tell("x", "2"))],
        timers: [Arm(command: "k", due:), Arm(command: "b", due:)],
      )
    })
  let t1_lines = [
    backend.Stored(
      line_id("t1", 1),
      contract.id("c2"),
      root("t1", "c2"),
      tell("x", "2"),
    ),
  ]
  let t1_timers = [
    Timer("b", due, 1, Armed, root("t1", "c2")),
    Timer("k", due, 1, Armed, root("t1", "c2")),
  ]
  let t2_lines = [
    backend.Stored(
      line_id("t2", 1),
      contract.id("c1"),
      root("t2", "c1"),
      fact("a", "1"),
    ),
  ]
  // A partition whose turns wrote only their records holds nothing here,
  // and is listed all the same.
  let assert Ok(_) =
    backend.turn(tabs(), contract.partition("t3"), fn(_) {
      #(
        Commit(record: record("c3", WasApplied("")), lines: [], timers: []),
        dynamic.nil(),
      )
    })
  // A turn rolled back leaves no partition behind.
  let assert Ok(_) =
    backend.turn(tabs(), contract.partition("t4"), fn(_) {
      #(Rollback, dynamic.nil())
    })
  assert backend.contents(tabs(), None)
    == Ok([
      backend.Contents(t1(), t1_lines, t1_timers),
      backend.Contents(contract.partition("t2"), t2_lines, []),
      backend.Contents(contract.partition("t3"), [], []),
    ])
  assert backend.contents(tabs(), Some(t1()))
    == Ok([backend.Contents(t1(), t1_lines, t1_timers)])
  assert backend.contents(tabs(), Some(contract.partition("none"))) == Ok([])
  assert backend.contents(contract.name("other"), None) == Ok([])
}
