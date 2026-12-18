//// The backend port, with no state machine above it: the same tests on every
//// backend.

import gleam/dict
import gleam/dynamic
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import shire/backend.{
  type Ending, type Reading, type Session, Arm, Armed, Commit, Decided, Disarm,
  Disarmed, Fired, Line, Reading, Rollback, Spend, Tell, Timer, TurnCrashed,
  WasApplied, WasRefused, storage_turn,
}
import shire/contract
import shire/internal/turn
import shire/memory
import shire/storage.{For, Whole}
import shire/work.{
  type LineId, Deliver, Fire, LineId, Open, Parked, TimerId, Track,
}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/holds

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_committed_turn_writes_its_record_lines_and_timers),
    scenario.of(an_id_is_recorded_per_partition),
    scenario.of(a_derived_turn_writes_one_turn_down_its_chain),
    scenario.of(
      a_turn_that_stores_a_call_s_result_begins_a_new_chain_at_its_root,
    ),
    scenario.of(arming_a_signal_again_replaces_it_and_disarming_marks_it),
    scenario.of(a_rolled_back_turn_writes_nothing),
    scenario.of(a_turn_that_crashes_writes_nothing_and_lets_the_partition_go),
    scenario.of(the_memory_storage_keeps_states_as_values),
    scenario.of(lines_are_numbered_in_their_partition_in_commit_order),
    scenario.of(a_reader_reads_from_its_own_place_and_never_moves_back),
    scenario.of(a_reader_reads_the_lines_addressed_to_it_and_no_others),
    scenario.of(
      a_walk_goes_in_commit_order_and_its_mark_moves_past_what_it_walked,
    ),
    scenario.of(a_walk_that_stops_at_its_limit_says_more_may_follow),
    scenario.of(a_place_is_never_claimed_with_a_head_behind_it),
    scenario.of(settling_changes_only_a_record_still_owed),
    scenario.of(a_mark_only_moves_forward),
    scenario.of(
      a_place_claimed_by_one_copy_is_not_offered_to_another_until_it_lapses,
    ),
    scenario.of(due_timers_are_those_armed_and_due_by_the_clock),
    scenario.of(tracks_are_kept_and_those_set_aside_listed),
    scenario.of(a_track_is_kept_only_while_its_work_waits_at_its_place),
    scenario.of(a_begun_call_is_tried_again_only_once_its_patience_lapses),
    scenario.of(passing_over_a_timer_never_armed_writes_nothing),
    scenario.of(a_persons_act_writes_only_while_the_work_waits_parked),
    scenario.of(a_timer_disarmed_or_armed_anew_loses_the_track_of_its_instance),
    scenario.of(contents_are_every_partitions_lines_and_timers),
    scenario.of(
      a_holder_that_lets_go_of_its_claims_offers_them_to_another_copy_at_once,
    ),
  ]
}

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
  Decided(
    id: contract.id(id),
    command: "d-" <> id,
    outcome:,
    source: backend.Direct("origin of " <> id),
    at: start(),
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
) -> Result(dynamic.Dynamic, backend.TurnFailure) {
  run_under(backend, "e", work)
}

/// A turn of `t1` under the id `id`.
fn run_under(
  backend: backend.Backend,
  id: String,
  work: fn(Session) -> Ending,
) -> Result(dynamic.Dynamic, backend.TurnFailure) {
  backend.turn(tabs(), t1(), unguarded(id), fn(session) {
    #(work(session), dynamic.nil())
  })
}

fn snapshot(rig: Rig, backend) -> memory.Snapshot {
  let assert Ok(snapshot) =
    rig.snapshot(rig, of: backend, state_machine: tabs(), partition: t1())
  snapshot
}

fn a_committed_turn_writes_its_record_lines_and_timers(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let due = timestamp.add(start(), duration.hours(1))
  let line =
    Line(
      cause: contract.id("c1"),
      message: Tell(
        to: contract.name("other"),
        partition: contract.partition("p"),
        body: "hello",
      ),
    )
  let assert Ok(_) =
    run_under(backend, "c1", fn(session) {
      assert session.record == None
      Commit(
        record: record("c1", WasApplied("")),
        lines: [line],
        timers: [
          Arm(signal: "remind|t1", due:),
        ],
        owes: option.None,
        settled: [],
      )
    })
  assert snapshot(rig, backend)
    == memory.Snapshot(
      recorded: [record("c1", WasApplied(""))],
      // A direct command begins its chain: its lines are one turn down,
      // and a timer that waits for the clock begins a new chain.
      lines: [#(line, work.Chain(root("t1", "c1"), 1))],
      timers: [
        Timer(
          signal: "remind|t1",
          due:,
          generation: 1,
          status: Armed,
          chain: work.Chain(root("t1", "c1"), 0),
        ),
      ],
    )
  let assert Ok(_) =
    run_under(backend, "c1", fn(session) {
      assert session.record == Some(record("c1", WasApplied("")))
      Commit(
        record: record("c2", WasRefused("no")),
        lines: [],
        timers: [],
        owes: option.None,
        settled: [],
      )
    })
  assert snapshot(rig, backend).recorded
    == [record("c1", WasApplied("")), record("c2", WasRefused("no"))]
}

fn an_id_is_recorded_per_partition(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("c1", WasApplied("")),
        lines: [],
        timers: [],
        owes: option.None,
        settled: [],
      )
    })
  let assert Ok(_) =
    backend.turn(tabs(), contract.partition("t2"), unguarded("c1"), fn(session) {
      assert session.record == None
      #(
        Commit(
          record: record("c1", WasRefused("no")),
          lines: [],
          timers: [],
          owes: option.None,
          settled: [],
        ),
        dynamic.nil(),
      )
    })
  assert backend.recorded(tabs(), t1(), contract.id("c1"))
    == Ok(Some(record("c1", WasApplied(""))))
  assert backend.recorded(tabs(), contract.partition("t2"), contract.id("c1"))
    == Ok(Some(record("c1", WasRefused("no"))))
}

fn a_derived_turn_writes_one_turn_down_its_chain(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let chain = work.Chain(root("t9", "c0"), 4)
  let later = timestamp.add(start(), duration.minutes(5))
  let line = Line(cause: contract.id("d1"), message: fact("a", "1"))
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: backend.Decided(
          id: contract.id("d1"),
          command: "",
          outcome: WasApplied(""),
          source: backend.Derived(chain),
          at: start(),
        ),
        lines: [line],
        timers: [
          Arm(signal: "now", due: start()),
          Arm(signal: "later", due: later),
        ],
        owes: option.None,
        settled: [],
      )
    })
  let snapshot = snapshot(rig, backend)
  assert snapshot.lines == [#(line, work.Chain(root("t9", "c0"), 5))]
  // Due by the turn's time, a timer is one turn down; one that waits for
  // the clock begins a new chain at the same root.
  assert snapshot.timers
    == [
      Timer("later", later, 1, Armed, work.Chain(root("t9", "c0"), 0)),
      Timer("now", start(), 1, Armed, work.Chain(root("t9", "c0"), 5)),
    ]
}

fn a_turn_that_stores_a_call_s_result_begins_a_new_chain_at_its_root(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let call =
    Line(
      cause: contract.id("d1"),
      message: backend.Call(outside: "stamp", body: "x"),
    )
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: backend.Decided(
          id: contract.id("d1"),
          command: "",
          outcome: WasApplied(""),
          source: backend.Derived(work.Chain(root("t9", "c0"), 3)),
          at: start(),
        ),
        lines: [call],
        timers: [],
        owes: option.None,
        settled: [],
      )
    })
  let called = line_id("t1", 1)
  let came = contract.Answered("done")
  assert turn.store(
      backend,
      called,
      contract.id("r1"),
      work.Chain(root("t9", "c0"), 4),
      came,
    )
    == turn.Stored
  // A result arrives from outside the system: its turn stands at depth 0
  // of the call's root, and writes the call's answer one turn down.
  let snapshot = snapshot(rig, backend)
  assert snapshot.lines
    == [
      #(call, work.Chain(root("t9", "c0"), 4)),
      #(
        backend.answer_line(contract.id("r1"), called, came),
        work.Chain(root("t9", "c0"), 1),
      ),
    ]
  assert list.filter(snapshot.recorded, fn(record) {
      record.id == contract.id("r1")
    })
    == [
      backend.Noted(
        id: contract.id("r1"),
        chain: work.Chain(root("t9", "c0"), 0),
        at: start(),
      ),
    ]
}

fn arming_a_signal_again_replaces_it_and_disarming_marks_it(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let early = timestamp.add(start(), duration.minutes(1))
  let late = timestamp.add(start(), duration.minutes(9))
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("c1", WasApplied("")),
        lines: [],
        timers: [
          Arm(signal: "a", due: early),
          Arm(signal: "b", due: early),
          Disarm(signal: "unknown"),
        ],
        owes: option.None,
        settled: [],
      )
    })
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("c2", WasApplied("")),
        lines: [],
        timers: [
          Arm(signal: "a", due: late),
        ],
        owes: option.None,
        settled: [],
      )
    })
  // Two signals are two timers; the same signal again is the same
  // timer, armed a second time.
  assert snapshot(rig, backend).timers
    == [
      Timer("a", late, 2, Armed, work.Chain(root("t1", "c2"), 0)),
      Timer("b", early, 1, Armed, work.Chain(root("t1", "c1"), 0)),
    ]
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("c3", WasApplied("")),
        lines: [],
        timers: [
          Disarm(signal: "a"),
        ],
        owes: option.None,
        settled: [],
      )
    })
  assert snapshot(rig, backend).timers
    == [
      Timer("a", late, 2, Disarmed, work.Chain(root("t1", "c2"), 0)),
      Timer("b", early, 1, Armed, work.Chain(root("t1", "c1"), 0)),
    ]
}

fn a_rolled_back_turn_writes_nothing(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let store = rig.storage(rig, fn(_) { holds.initial() })
  let assert Ok(_) =
    run(backend, fn(session) {
      let turn =
        storage_turn(on: backend, partition: t1(), native: session.native)
      let assert Ok(Nil) =
        store.save(turn, changed(holds.initial(), [holds.LimitSet(50)]))
      Rollback
    })
  assert snapshot(rig, backend) == memory.Snapshot([], [], [])
  let assert Ok(state) =
    querying(backend, t1(), fn(query) { store.load(query, Whole) })
  assert state == holds.initial()
}

fn a_turn_that_crashes_writes_nothing_and_lets_the_partition_go(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let store = rig.storage(rig, fn(_) { holds.initial() })
  let assert Error(TurnCrashed(_)) =
    run(backend, fn(session) {
      let turn =
        storage_turn(on: backend, partition: t1(), native: session.native)
      let assert Ok(Nil) =
        store.save(turn, changed(holds.initial(), [holds.LimitSet(50)]))
      panic as "a defect"
    })
  assert snapshot(rig, backend) == memory.Snapshot([], [], [])
  // The partition is free again.
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("c1", WasApplied("")),
        lines: [],
        timers: [],
        owes: option.None,
        settled: [],
      )
    })
}

fn the_memory_storage_keeps_states_as_values(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let store = rig.storage(rig, fn(_) { holds.initial() })
  let assert Ok(_) =
    run(backend, fn(session) {
      let turn =
        storage_turn(on: backend, partition: t1(), native: session.native)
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
      Commit(
        record: record("c1", WasApplied("")),
        lines: [],
        timers: [],
        owes: option.None,
        settled: [],
      )
    })
  use query <- querying(backend, t1())
  let assert Ok(state) = store.load(query, Whole)
  assert state == holds.State(70, dict.from_list([#("h1", holds.Held(20))]))
  // A query cannot save.
  let assert Error(storage.SaveFailed(_)) =
    store.save(query, changed(state, []))
  // Another partition does not see it.
  use other <- querying(backend, contract.partition("t2"))
  assert store.load(other, Whole) == Ok(holds.initial())
}

/// What `read` makes of a query of `partition` of the tabs.
fn querying(
  backend: backend.Backend,
  partition: contract.Partition,
  read: fn(storage.Turn) -> a,
) -> a {
  let assert Ok(done) =
    backend.query(tabs(), partition, fn(native) {
      dynamic_of(read(storage_turn(on: backend, partition:, native:)))
    })
  as_is(done.0)
}

@external(erlang, "shire_conformance_ffi", "identity")
fn dynamic_of(value: a) -> dynamic.Dynamic

@external(erlang, "shire_conformance_ffi", "identity")
fn as_is(value: dynamic.Dynamic) -> a

// The port's reading side: line numbers, places, due timers and tracks.

fn fact(kind: String, body: String) -> backend.Message {
  backend.Fact(of: tabs(), kind:, body:)
}

fn commit_lines(
  backend: backend.Backend,
  partition: contract.Partition,
  id: String,
  messages: List(backend.Message),
) -> Nil {
  let assert Ok(_) =
    backend.turn(tabs(), partition, unguarded(id), fn(_) {
      #(
        Commit(
          record: record(id, WasApplied("")),
          lines: list.map(messages, Line(cause: contract.id(id), message: _)),
          timers: [],
          owes: option.None,
          settled: [],
        ),
        dynamic.nil(),
      )
    })
  Nil
}

fn unguarded(id: String) -> backend.Entry {
  backend.Entry(contract.id(id), backend.Unguarded)
}

fn line_id(partition: String, seq: Int) -> LineId {
  LineId(of: tabs(), partition: contract.partition(partition), seq:)
}

/// A claim of the holder `me` at `at`, for a minute.
fn claim_at(me: String, at: timestamp.Timestamp) -> backend.Claim {
  backend.Claim(
    holder: me,
    now: at,
    until: timestamp.add(at, duration.minutes(1)),
  )
}

/// What one reading is offered, as `system.pending` finds it through the
/// port: surveyed, walked, noted, its heads found and claimed.
fn offer_to(
  backend: backend.Backend,
  reading: Reading,
  claim: backend.Claim,
) -> List(LineId) {
  let assert Ok(survey) = backend.survey(reading.reader, [tabs()], 100, claim)
  let mark = list.key_find(survey.marks, tabs()) |> result.unwrap(backend.start)
  let assert Ok(walked) = backend.walk(tabs(), [#(reading, mark)], 100)
  let assert Ok(noted) = backend.note(reading.reader, walked, claim)
  let places =
    list.append(
      noted,
      list.filter(places_of(survey), fn(place) {
        !list.any(noted, fn(other) { other.partition == place.partition })
      }),
    )
  let assert Ok(heads) =
    backend.heads(tabs(), list.map(places, fn(place) { #(reading, place) }))
  let assert Ok(claimed) =
    backend.claim(
      reading.reader,
      list.map(heads, fn(head) { work.Deliver(reading.reader, head.1) }),
      claim,
    )
  list.filter_map(claimed, fn(work) {
    case work {
      work.Deliver(line:, ..) -> Ok(line)
      _ -> Error(Nil)
    }
  })
  |> list.sort(fn(a, b) {
    string.compare(
      contract.partition_text(a.partition),
      contract.partition_text(b.partition),
    )
  })
}

fn heads(backend: backend.Backend, reading: Reading) -> List(LineId) {
  offer_to(backend, reading, claim_at("me", start()))
}

fn reading(reader: String, kinds: List(String)) -> Reading {
  Reading(
    reader: contract.name(reader),
    source: tabs(),
    kinds: list.map(kinds, fn(kind) { #(kind, backend.start) }),
  )
}

fn tell(to: String, body: String) -> backend.Message {
  Tell(to: contract.name(to), partition: t1(), body:)
}

fn lines_are_numbered_in_their_partition_in_commit_order(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [fact("a", "1"), fact("b", "2")])
  commit_lines(backend, contract.partition("t2"), "c2", [fact("a", "3")])
  commit_lines(backend, t1(), "c3", [fact("a", "4")])
  let x = reading("x", ["a", "b"])
  let read = fn() {
    heads(backend, x)
    |> list.map(fn(id) {
      let assert Ok(Some(line)) = backend.line(id)
      let assert backend.Fact(body:, ..) = line.message
      #(id, body)
    })
  }
  assert read() == [#(line_id("t1", 1), "1"), #(line_id("t2", 1), "3")]
  let assert Ok(True) = backend.advance(contract.name("x"), line_id("t1", 1))
  assert read() == [#(line_id("t1", 2), "2"), #(line_id("t2", 1), "3")]
  let assert Ok(True) = backend.advance(contract.name("x"), line_id("t1", 2))
  assert read() == [#(line_id("t1", 3), "4"), #(line_id("t2", 1), "3")]
}

fn a_reader_reads_from_its_own_place_and_never_moves_back(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [fact("a", "1"), fact("b", "2")])
  commit_lines(backend, contract.partition("t2"), "c2", [fact("a", "3")])
  commit_lines(backend, t1(), "c3", [fact("a", "4")])
  let x = reading("x", ["a"])
  let y = reading("y", ["a"])
  assert heads(backend, x) == [line_id("t1", 1), line_id("t2", 1)]
  let assert Ok(True) = backend.advance(contract.name("x"), line_id("t1", 1))
  // Line 2 is of a kind `x` does not read: its next is line 3.
  assert heads(backend, x) == [line_id("t1", 3), line_id("t2", 1)]
  // A place moves past its head only, and never back.
  let assert Ok(True) = backend.advance(contract.name("x"), line_id("t1", 3))
  let assert Ok(False) = backend.advance(contract.name("x"), line_id("t1", 1))
  assert heads(backend, x) == [line_id("t2", 1)]
  // Another reader keeps its own place, from the beginning.
  assert heads(backend, y) == [line_id("t1", 1), line_id("t2", 1)]
  // A reader that hears no fact kind reads none of them.
  assert heads(backend, reading("z", [])) == []
  // What a place has passed is what reconciliation reads.
  assert backend.places(contract.name("x"), tabs())
    == Ok([#(t1(), 4), #(contract.partition("t2"), 1)])
}

fn a_reader_reads_the_lines_addressed_to_it_and_no_others(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [
    tell("x", "1"),
    fact("a", "2"),
    tell("y", "3"),
    tell("x", "4"),
    tell("nowhere", "5"),
  ])
  assert heads(backend, reading("x", [])) == [line_id("t1", 1)]
  assert heads(backend, reading("y", [])) == [line_id("t1", 3)]
  assert heads(backend, reading("w", ["a"])) == [line_id("t1", 2)]
  let assert Ok(True) = backend.advance(contract.name("x"), line_id("t1", 1))
  assert heads(backend, reading("x", [])) == [line_id("t1", 4)]
  // Lines addressed to a state machine none of those given: nobody of them
  // reads it.
  let assert Ok(unread) =
    backend.unread(tabs(), [contract.name("x"), contract.name("y")])
  assert list.map(unread, fn(line) { line.id }) == [line_id("t1", 5)]
}

fn a_walk_goes_in_commit_order_and_its_mark_moves_past_what_it_walked(
  rig: Rig,
) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, contract.partition("t2"), "c1", [fact("a", "1")])
  commit_lines(backend, t1(), "c2", [fact("b", "2"), fact("a", "3")])
  commit_lines(backend, contract.partition("t2"), "c3", [fact("a", "4")])
  let x = reading("x", ["a"])
  let walk = fn(mark) {
    let assert Ok([walked]) = backend.walk(tabs(), [#(x, mark)], 2)
    #(list.map(walked.lines, fn(line) { line.id }), walked.mark)
  }
  let #(first, mark) = walk(backend.start)
  // Two lines walked, of which x reads one.
  assert first == [line_id("t2", 1)]
  let #(second, mark) = walk(mark)
  assert second == [line_id("t1", 2), line_id("t2", 2)]
  // Nothing past the last line: the mark stays.
  assert walk(mark) == #([], mark)
}

/// A walk that stops at its limit says more lines may be past its mark,
/// whether or not there are; one that stops short of it says there are
/// none.
fn a_walk_that_stops_at_its_limit_says_more_may_follow(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [fact("a", "1"), fact("a", "2")])
  let x = reading("x", ["a"])
  let assert Ok([at_limit]) = backend.walk(tabs(), [#(x, backend.start)], 2)
  assert at_limit.more
  let assert Ok([short]) = backend.walk(tabs(), [#(x, backend.start)], 3)
  assert !short.more
}

/// A place is claimed with its head, a line at or after its next: a head
/// behind the place claims nothing, so a place never moves back.
fn a_place_is_never_claimed_with_a_head_behind_it(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [fact("a", "1"), fact("a", "2")])
  let x = reading("x", ["a"])
  let claim = claim_at("me", start())
  assert offer_to(backend, x, claim) == [line_id("t1", 1)]
  let assert Ok(True) = backend.advance(x.reader, line_id("t1", 1))
  let assert Ok(survey) = backend.survey(x.reader, [tabs()], 100, claim)
  let assert [place] = places_of(survey)
  assert place.next == 2
  assert backend.claim(
      x.reader,
      [work.Deliver(x.reader, line_id("t1", 1))],
      claim,
    )
    == Ok([])
  let second = work.Deliver(x.reader, line_id("t1", 2))
  assert backend.claim(x.reader, [second], claim) == Ok([second])
}

/// A settled answer is written once: settling an id whose record is no
/// longer owed leaves the record as it is.
fn settling_changes_only_a_record_still_owed(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let commit = fn(id, outcome, settled) {
    let assert Ok(_) =
      backend.turn(tabs(), t1(), unguarded(id), fn(_) {
        #(
          Commit(
            record: record(id, outcome),
            lines: [],
            timers: [],
            owes: option.None,
            settled:,
          ),
          dynamic.nil(),
        )
      })
    Nil
  }
  let settled = fn(id) {
    backend.Settled(
      owing: backend.OwedToCaller(
        id: contract.id(id),
        command: "d-" <> id,
        since: start(),
      ),
      answer: "late",
    )
  }
  commit("c1", WasRefused("no"), [])
  commit("c2", WasApplied("yes"), [])
  commit("c3", WasApplied(""), [settled("c1"), settled("c2")])
  assert snapshot(rig, backend).recorded
    |> list.filter(fn(one) { one.id != contract.id("c3") })
    == [record("c1", WasRefused("no")), record("c2", WasApplied("yes"))]
}

/// A scan mark is a hint: copies that walked a source as far as each
/// other at once may note out of order, and the mark stays at the
/// furthest. A mark that stayed behind costs a walk again, never work.
fn a_mark_only_moves_forward(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [fact("a", "1")])
  commit_lines(backend, contract.partition("t2"), "c2", [fact("a", "2")])
  let x = reading("x", ["a"])
  let claim = claim_at("me", start())
  let assert Ok([near]) = backend.walk(tabs(), [#(x, backend.start)], 1)
  let assert Ok([far]) = backend.walk(tabs(), [#(x, near.mark)], 1)
  assert far.mark != near.mark
  // The copy that walked further notes first; the other, behind it, last.
  let assert Ok(_) = backend.note(x.reader, [far], claim)
  let assert Ok(_) = backend.note(x.reader, [near], claim)
  let assert Ok(survey) = backend.survey(x.reader, [tabs()], 100, claim)
  assert list.key_find(survey.marks, tabs()) == Ok(far.mark)
  // Both lines were noted, whatever the order: each is offered.
  assert offer_to(backend, x, claim) == [line_id("t1", 1), line_id("t2", 1)]
}

fn a_place_claimed_by_one_copy_is_not_offered_to_another_until_it_lapses(
  rig: Rig,
) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [fact("a", "1")])
  let x = reading("x", ["a"])
  assert offer_to(backend, x, claim_at("one", start())) == [line_id("t1", 1)]
  assert offer_to(backend, x, claim_at("two", start())) == []
  // Its holder is offered it again.
  assert offer_to(backend, x, claim_at("one", start())) == [line_id("t1", 1)]
  let later = timestamp.add(start(), duration.minutes(2))
  assert offer_to(backend, x, claim_at("two", later)) == [line_id("t1", 1)]
  // Tried again later: not offered before then, to anyone.
  let work = Deliver(contract.name("x"), line_id("t1", 1))
  let again = timestamp.add(later, duration.minutes(5))
  let assert Ok(Nil) =
    backend.keep_track(
      work,
      Track(1, 1, Some(again), Some(work.Conflict), Open),
    )
  assert offer_to(backend, x, claim_at("two", later)) == []
  assert backend.offered(contract.name("x"), line_id("t1", 1), later)
    == Ok(False)
  assert backend.offered(contract.name("x"), line_id("t1", 1), again)
    == Ok(True)
  assert offer_to(backend, x, claim_at("one", again)) == [line_id("t1", 1)]
  // Parked: not offered until it is retried.
  let assert Ok(Nil) =
    backend.keep_track(
      work,
      Track(2, 2, None, Some(work.Conflict), Parked(work.Conflict, again)),
    )
  assert offer_to(backend, x, claim_at("one", again)) == []
  let assert Ok(Nil) = backend.keep_track(work, Track(0, 0, None, None, Open))
  assert offer_to(backend, x, claim_at("one", again)) == [line_id("t1", 1)]
}

fn due_timers_are_those_armed_and_due_by_the_clock(rig: Rig) {
  let clock = memory.clock(at: start())
  let backend = rig.backend(rig, clock)
  let soon = timestamp.add(start(), duration.minutes(1))
  let later = timestamp.add(start(), duration.minutes(9))
  let assert Ok(_) =
    run(backend, fn(session) {
      assert session.timers == []
      Commit(
        record: record("c1", WasApplied("")),
        lines: [],
        timers: [
          Arm(signal: "k", due: soon),
          Arm(signal: "j", due: later),
          Arm(signal: "off", due: soon),
          Disarm(signal: "off"),
        ],
        owes: option.None,
        settled: [],
      )
    })
  let due = fn(at) {
    let assert Ok(survey) = backend.survey(tabs(), [], 100, claim_at("one", at))
    timers_of(survey)
  }
  assert due(start()) == []
  let k = TimerId(of: tabs(), partition: t1(), signal: "k", generation: 1)
  assert due(soon) == [#(k, soon)]
  assert backend.next_wake([tabs()], claim_at("me", start())) == Ok(Some(soon))
  // Claimed by one copy: not due for another until the claim lapses.
  assert backend.claim(tabs(), [Fire(k)], claim_at("one", soon))
    == Ok([Fire(k)])
  let assert Ok(survey) = backend.survey(tabs(), [], 100, claim_at("two", soon))
  assert timers_of(survey) == []
  assert backend.claim(tabs(), [Fire(k)], claim_at("two", soon)) == Ok([])
  assert backend.next_wake([tabs()], claim_at("two", soon))
    == Ok(Some(timestamp.add(soon, duration.minutes(1))))
  let assert Ok(_) =
    run(backend, fn(session) {
      // Every row, whatever its status, in the order of their keys.
      let assert [
        Timer(signal: "j", status: Armed, ..),
        Timer(signal: "k", status: Armed, ..),
        Timer(signal: "off", status: Disarmed, ..),
      ] = session.timers
      Rollback
    })
  // Spent as another instance: nothing. As its own: it no longer fires.
  let spend = fn(id, generation) {
    let assert Ok(_) =
      run(backend, fn(_) {
        Commit(
          record: record(id, WasApplied("")),
          lines: [],
          timers: [
            Spend(signal: "k", generation:),
          ],
          owes: option.None,
          settled: [],
        )
      })
    Nil
  }
  spend("f2", 2)
  assert list.length(due(soon)) == 1
  spend("f1", 1)
  assert due(soon) == []
  let assert [j] = due(later)
  assert { j.0 }.signal == "j"
  assert snapshot(rig, backend).timers
    |> list.map(fn(timer) { #(timer.signal, timer.status) })
    == [#("j", Armed), #("k", Fired), #("off", Disarmed)]
  // A fired row keeps the instant it was due at, read in a turn: what a
  // workflow's spent deadline is.
  let assert Ok(_) =
    run(backend, fn(session) {
      let assert [_, Timer(signal: "k", status: Fired, due:, ..), _] =
        session.timers
      assert due == soon
      Rollback
    })
  Nil
}

fn tracks_are_kept_and_those_set_aside_listed(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  // A line x reads, and a timer, both waiting at their places.
  commit_lines(backend, t1(), "c1", [fact("a", "1")])
  let assert [_] =
    offer_to(backend, reading("x", ["a"]), claim_at("one", start()))
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("c2", WasApplied("")),
        lines: [],
        timers: [
          Arm(signal: "k", due: start()),
        ],
        owes: option.None,
        settled: [],
      )
    })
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

fn a_track_is_kept_only_while_its_work_waits_at_its_place(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [fact("a", "1")])
  let x = reading("x", ["a"])
  assert offer_to(backend, x, claim_at("one", start())) == [line_id("t1", 1)]
  let work = Deliver(contract.name("x"), line_id("t1", 1))
  // Parked, a person passes it over while a copy's turn on it fails: the
  // copy's track, written after, does not undo the skip.
  let parked =
    Track(1, 1, None, Some(work.Conflict), Parked(work.Conflict, start()))
  let assert Ok(Nil) = backend.keep_track(work, parked)
  let skipped = Track(..parked, status: work.Skipped("ana", "why", start()))
  assert backend.pass_over(work, skipped, None) == Ok(True)
  let assert Ok(Nil) =
    backend.keep_track(work, Track(2, 2, None, Some(work.Conflict), Open))
  assert backend.track(work) == Ok(Some(skipped))
  // Nor is a timer that has fired tracked.
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("c2", WasApplied("")),
        lines: [],
        timers: [
          Arm(signal: "k", due: start()),
        ],
        owes: option.None,
        settled: [],
      )
    })
  let k = Fire(TimerId(tabs(), t1(), "k", 1))
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("f1", WasApplied("")),
        lines: [],
        timers: [
          Spend(signal: "k", generation: 1),
        ],
        owes: option.None,
        settled: [],
      )
    })
  let assert Ok(Nil) =
    backend.keep_track(k, Track(1, 1, None, Some(work.Conflict), Open))
  assert backend.track(k) == Ok(None)
}

fn a_begun_call_is_tried_again_only_once_its_patience_lapses(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [
    backend.Call(outside: "mail", body: "hi"),
    backend.Call(outside: "mail", body: "ho"),
  ])
  let first = line_id("t1", 1)
  let second = line_id("t1", 2)
  let one = claim_at("one", start())
  let soon = timestamp.add(start(), duration.seconds(1))
  let lapsed = timestamp.add(start(), duration.minutes(1))
  assert backend.claim(tabs(), [work.Call(first), work.Call(second)], one)
    == Ok([work.Call(first), work.Call(second)])
  assert backend.begin_call(tabs(), first, one) == Ok(backend.Began)
  assert backend.begin_call(tabs(), second, one) == Ok(backend.Began)
  // The copy that began them records a try of each: one to be tried again
  // soon, one parked.
  let again = Track(1, 1, Some(soon), Some(work.Conflict), Open)
  let parked = Track(1, 1, None, None, Parked(work.Conflict, start()))
  let assert Ok(Nil) = backend.keep_track(work.Call(first), again)
  let assert Ok(Nil) = backend.keep_track(work.Call(second), parked)
  assert backend.track(work.Call(first)) == Ok(Some(again))
  // Before the patience lapses neither is offered, to the copy that began
  // them or to another, and each copy wakes when it lapses.
  let before = timestamp.add(lapsed, duration.milliseconds(-1))
  assert calls_offered(backend, claim_at("one", soon)) == []
  assert calls_offered(backend, claim_at("two", before)) == []
  assert backend.next_wake([tabs()], claim_at("one", soon)) == Ok(Some(lapsed))
  assert backend.next_wake([tabs()], claim_at("two", soon)) == Ok(Some(lapsed))
  // Then the one not parked is offered to every copy, its beginner too,
  // and is found begun.
  assert calls_offered(backend, claim_at("one", lapsed)) == [first]
  assert calls_offered(backend, claim_at("two", lapsed)) == [first]
  let two = claim_at("two", lapsed)
  assert backend.claim(tabs(), [work.Call(first), work.Call(second)], two)
    == Ok([work.Call(first)])
  assert backend.begin_call(tabs(), first, two) == Ok(backend.Lapsed)
  // Claimed, it is that copy's.
  assert calls_offered(backend, claim_at("one", lapsed)) == []
}

fn passing_over_a_timer_never_armed_writes_nothing(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let k = Fire(TimerId(tabs(), contract.partition("t9"), "k", 1))
  let skipped = Track(1, 1, None, None, work.Skipped("ana", "why", start()))
  assert backend.pass_over(k, skipped, None) == Ok(False)
  assert backend.track(k) == Ok(None)
  assert backend.contents(tabs(), None) == Ok([])
}

/// A person's acts on work: a retry (`unpark`) or a skip (`pass_over`)
/// writes only while the work waits at its place, parked. Work never
/// parked, work passed, and work another act took first are left as they
/// are, and the act says it did nothing; a skip writes no answer then.
fn a_persons_act_writes_only_while_the_work_waits_parked(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  commit_lines(backend, t1(), "c1", [fact("a", "1"), fact("a", "2")])
  let x = reading("x", ["a"])
  assert offer_to(backend, x, claim_at("one", start())) == [line_id("t1", 1)]
  let work = Deliver(contract.name("x"), line_id("t1", 1))
  let parked =
    Track(2, 2, None, Some(work.Conflict), Parked(work.Conflict, start()))
  let retried = Track(..work.untried, last: Some(work.Conflict))
  let skipped = Track(..parked, status: work.Skipped("ana", "why", start()))
  let owed =
    backend.Owed(
      partition: contract.partition("p"),
      line: backend.answer_line(
        contract.id("asked"),
        line_id("t1", 1),
        contract.PassedOver("ana", "why"),
      ),
      chain: work.Chain(root("t1", "c1"), 0),
      at: start(),
    )
  // Not parked: neither act writes.
  assert backend.unpark(work, retried) == Ok(False)
  assert backend.pass_over(work, skipped, Some(owed)) == Ok(False)
  assert backend.track(work) == Ok(None)
  assert backend.owed(contract.name("x")) == Ok([])
  assert backend.contents(contract.name("x"), None) == Ok([])
  // Parked: a retry writes, once.
  let assert Ok(Nil) = backend.keep_track(work, parked)
  assert backend.unpark(work, retried) == Ok(True)
  assert backend.track(work) == Ok(Some(retried))
  assert backend.unpark(work, retried) == Ok(False)
  assert backend.pass_over(work, skipped, Some(owed)) == Ok(False)
  assert backend.contents(contract.name("x"), None) == Ok([])
  // Parked again: a skip writes, once, with its answer; after it, nothing.
  let assert Ok(Nil) = backend.keep_track(work, parked)
  assert backend.pass_over(work, skipped, Some(owed)) == Ok(True)
  assert backend.pass_over(work, skipped, Some(owed)) == Ok(False)
  assert backend.unpark(work, retried) == Ok(False)
  assert backend.track(work) == Ok(Some(skipped))
  let assert Ok([backend.Contents(lines: [answer], ..)]) =
    backend.contents(contract.name("x"), None)
  assert answer.message == owed.line.message
  // The place moved past the line: the next is offered.
  assert offer_to(backend, x, claim_at("one", start())) == [line_id("t1", 2)]
}

/// A turn that disarms a timer, or arms it anew, deletes the track of the
/// instance it replaces, open or parked: that instance can never fire. A
/// track a person skipped stays.
fn a_timer_disarmed_or_armed_anew_loses_the_track_of_its_instance(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let arm = fn(id, signals) {
    let assert Ok(_) =
      run(backend, fn(_) {
        Commit(
          record: record(id, WasApplied("")),
          lines: [],
          timers: list.map(signals, fn(signal) { Arm(signal:, due: start()) }),
          owes: option.None,
          settled: [],
        )
      })
    Nil
  }
  arm("c1", ["k", "m", "n"])
  let k = fn(generation) { Fire(TimerId(tabs(), t1(), "k", generation)) }
  let m = Fire(TimerId(tabs(), t1(), "m", 1))
  let n = Fire(TimerId(tabs(), t1(), "n", 1))
  let parked =
    Track(1, 1, None, Some(work.Conflict), Parked(work.Conflict, start()))
  let open = Track(1, 1, Some(start()), Some(work.Conflict), Open)
  let assert Ok(Nil) = backend.keep_track(k(1), parked)
  let assert Ok(Nil) = backend.keep_track(m, open)
  let assert Ok(Nil) = backend.keep_track(n, parked)
  let skipped = Track(..parked, status: work.Skipped("ana", "why", start()))
  assert backend.pass_over(n, skipped, None) == Ok(True)
  // `k` armed anew, `m` and `n` disarmed.
  arm("c2", ["k"])
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("c3", WasApplied("")),
        lines: [],
        timers: [backend.Disarm("m"), backend.Disarm("n")],
        owes: option.None,
        settled: [],
      )
    })
  assert backend.track(k(1)) == Ok(None)
  assert backend.track(m) == Ok(None)
  assert backend.track(n) == Ok(Some(skipped))
  assert backend.set_aside() == Ok([#(n, skipped)])
  // The new instance is tracked as any.
  let assert Ok(Nil) = backend.keep_track(k(2), parked)
  assert backend.set_aside() == Ok([#(n, skipped), #(k(2), parked)])
}

fn contents_are_every_partitions_lines_and_timers(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  let due = timestamp.add(start(), duration.minutes(1))
  commit_lines(backend, contract.partition("t2"), "c1", [fact("a", "1")])
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("c2", WasApplied("")),
        lines: [Line(contract.id("c2"), tell("x", "2"))],
        timers: [
          Arm(signal: "k", due:),
          Arm(signal: "b", due:),
        ],
        owes: option.None,
        settled: [],
      )
    })
  let t1_lines = [
    backend.Stored(
      line_id("t1", 1),
      contract.id("c2"),
      work.Chain(root("t1", "c2"), 1),
      tell("x", "2"),
      tx: 0,
      at: start(),
    ),
  ]
  let t1_timers = [
    Timer("b", due, 1, Armed, work.Chain(root("t1", "c2"), 0)),
    Timer("k", due, 1, Armed, work.Chain(root("t1", "c2"), 0)),
  ]
  let t2_lines = [
    backend.Stored(
      line_id("t2", 1),
      contract.id("c1"),
      work.Chain(root("t2", "c1"), 1),
      fact("a", "1"),
      tx: 0,
      at: start(),
    ),
  ]
  // A partition whose turns wrote only their records holds nothing here,
  // and is listed all the same.
  let assert Ok(_) =
    backend.turn(tabs(), contract.partition("t3"), unguarded("c3"), fn(_) {
      #(
        Commit(
          record: record("c3", WasApplied("")),
          lines: [],
          timers: [],
          owes: option.None,
          settled: [],
        ),
        dynamic.nil(),
      )
    })
  // A turn rolled back leaves no partition behind.
  let assert Ok(_) =
    backend.turn(tabs(), contract.partition("t4"), unguarded("c4"), fn(_) {
      #(Rollback, dynamic.nil())
    })
  // Of each line, all but the commit's order, which the store gives.
  let contents = fn(partition) {
    backend.contents(tabs(), partition)
    |> result.map(
      list.map(_, fn(one: backend.Contents) {
        backend.Contents(
          ..one,
          lines: list.map(one.lines, fn(line) { backend.Stored(..line, tx: 0) }),
        )
      }),
    )
  }
  assert contents(None)
    == Ok([
      backend.Contents(t1(), t1_lines, t1_timers, []),
      backend.Contents(contract.partition("t2"), t2_lines, [], []),
      backend.Contents(contract.partition("t3"), [], [], []),
    ])
  assert contents(Some(t1()))
    == Ok([backend.Contents(t1(), t1_lines, t1_timers, [])])
  assert backend.contents(tabs(), Some(contract.partition("none"))) == Ok([])
  assert backend.contents(contract.name("other"), None) == Ok([])
}

fn a_holder_that_lets_go_of_its_claims_offers_them_to_another_copy_at_once(
  rig: Rig,
) {
  let backend = rig.backend(rig, memory.clock(at: start()))
  // A fact x reads, a call tabs made, and a timer of tabs due.
  commit_lines(backend, t1(), "c1", [fact("a", "1")])
  commit_lines(backend, contract.partition("t2"), "c2", [
    backend.Call(outside: "mail", body: "hi"),
  ])
  let assert Ok(_) =
    run(backend, fn(_) {
      Commit(
        record: record("c3", WasApplied("")),
        lines: [],
        timers: [
          Arm(signal: "k", due: start()),
        ],
        owes: option.None,
        settled: [],
      )
    })
  let x = reading("x", ["a"])
  let k = TimerId(tabs(), t1(), "k", 1)
  let call = line_id("t2", 1)
  let one = claim_at("one", start())
  let two = claim_at("two", start())
  // The copy `one` takes all three, and begins the call.
  assert offer_to(backend, x, one) == [line_id("t1", 1)]
  assert calls_offered(backend, one) == [call]
  assert backend.claim(tabs(), [Fire(k), work.Call(call)], one)
    == Ok([Fire(k), work.Call(call)])
  assert backend.begin_call(tabs(), call, one) == Ok(backend.Began)
  // Another holder's letting go lets go of nothing of `one`'s.
  assert backend.release(x.reader, "two") == Ok(Nil)
  assert backend.release(tabs(), "two") == Ok(Nil)
  assert offer_to(backend, x, two) == []
  assert backend.claim(tabs(), [Fire(k), work.Call(call)], two) == Ok([])
  // `one` lets go: what it took is the other copy's at once, by the same
  // clock; the call it began stays held for its patience.
  assert backend.release(x.reader, "one") == Ok(Nil)
  assert backend.release(tabs(), "one") == Ok(Nil)
  assert offer_to(backend, x, two) == [line_id("t1", 1)]
  assert backend.claim(tabs(), [Fire(k), work.Call(call)], two) == Ok([Fire(k)])
  assert calls_offered(backend, two) == []
  assert backend.begin_call(tabs(), call, two) == Ok(backend.NotBegun)
}

/// The calls of the tabs offered to a claim's holder.
fn calls_offered(
  backend: backend.Backend,
  claim: backend.Claim,
) -> List(work.LineId) {
  let assert Ok(survey) = backend.survey(tabs(), [], 100, claim)
  list.filter_map(survey.offers, fn(offer) {
    case offer {
      backend.Ready(work.Call(call), ..) -> Ok(call)
      _ -> Error(Nil)
    }
  })
}

/// The places behind a survey offers.
fn places_of(survey: backend.Survey) -> List(backend.Candidate) {
  list.filter_map(survey.offers, fn(offer) {
    case offer {
      backend.Behind(place) -> Ok(place)
      _ -> Error(Nil)
    }
  })
}

/// The timer instances due a survey offers, with when each was due.
fn timers_of(
  survey: backend.Survey,
) -> List(#(work.TimerId, timestamp.Timestamp)) {
  list.filter_map(survey.offers, fn(offer) {
    case offer {
      backend.Ready(Fire(timer), since) -> Ok(#(timer, since))
      _ -> Error(Nil)
    }
  })
}
