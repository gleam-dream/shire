//// One read of a partition: its state, its armed timers and its count of
//// turns, all of one moment. A context whose every turn moves its one
//// timer to the hour its state counts is read while turns run beside the
//// read: every read finds the timer where the state says, the count of
//// turns the state's, and a later read is never older.

import canton.{Accept, Applied}
import canton/contract.{type Codec, Codec, DecodeError}
import canton/memory
import canton/system.{type Snapshot, Armed, Snapshot}
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import canton_conformance/support/origin
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_partition_never_reads_as_nothing_happened),
    scenario.of(the_one_read_agrees_with_itself_under_concurrent_turns),
  ]
}

fn t0() -> Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

fn hours(n: Int) -> Timestamp {
  timestamp.add(t0(), duration.hours(n))
}

type Timer {
  Due
}

fn timers() -> Codec(Timer) {
  Codec(encode: fn(_) { "due" }, decode: fn(text) {
    case text {
      "due" -> Ok(Due)
      _ -> Error(DecodeError("not a timer: " <> text))
    }
  })
}

fn definition(storage) -> canton.Defined(Int, Nil, Nil, Timer, Nil, Nil) {
  canton.context(
    named: contract.name("pushes"),
    storage:,
    evolve: fn(pushed, _) { pushed + 1 },
  )
  |> canton.accepts(
    contract.inbox(
      of: contract.name("pushes"),
      commands: contract.nothing(),
      key: fn(_) { contract.partition("one") },
    ),
    decide: fn(pushed, _at, _) {
      Accept([Nil], [canton.arm(at: hours(pushed + 1), timer: Due)])
    },
  )
  |> canton.timers(codec: timers(), fire: fn(_, _, _) {
    canton.Reaction([], [])
  })
}

fn a_partition_never_reads_as_nothing_happened(rig: Rig) {
  let #(plan, pushes) =
    system.plan(origins: origin.codec())
    |> system.add(definition(rig.storage(rig, fn(_) { 0 })))
  let assert Ok(started) =
    system.start(plan, on: rig.backend(rig, memory.clock(at: t0())))
  let assert Ok(pushes) = system.get(started, pushes)
  assert system.read(pushes, contract.partition("one"))
    == Ok(Snapshot(state: 0, armed: [], turns: 0, owed: []))
  assert system.send(pushes, contract.id("p"), origin.a_test(), Nil)
    == Applied(Nil)
  // Sent again: answered from its record, no turn.
  assert system.send(pushes, contract.id("p"), origin.a_test(), Nil)
    == Applied(Nil)
  assert system.read(pushes, contract.partition("one"))
    == Ok(Snapshot(state: 1, armed: [Armed(Due, hours(1))], turns: 1, owed: []))
}

fn the_one_read_agrees_with_itself_under_concurrent_turns(rig: Rig) {
  let #(plan, pushes) =
    system.plan(origins: origin.codec())
    |> system.add(definition(rig.storage(rig, fn(_) { 0 })))
  let assert Ok(started) =
    system.start(plan, on: rig.backend(rig, memory.clock(at: t0())))
  let assert Ok(pushes) = system.get(started, pushes)
  let writers = 4
  let each = 15
  let done = process.new_subject()
  list.each(one_to(writers), fn(writer) {
    process.spawn(fn() {
      list.each(one_to(each), fn(n) {
        let id = int.to_string(writer) <> "-" <> int.to_string(n)
        send_until_applied(pushes, id)
      })
      process.send(done, Nil)
    })
  })
  let reads = read_until(pushes, writers * each, [])
  list.each(one_to(writers), fn(_) {
    let assert Ok(Nil) = process.receive(done, 60_000)
  })
  // Each read is of one moment: the timer is where the state puts it, and
  // the state counts the turns.
  list.each(reads, fn(read: Snapshot(Int, Timer)) {
    case read.state {
      0 -> {
        assert read.armed == []
      }
      pushed -> {
        assert read.armed == [Armed(Due, hours(pushed))]
      }
    }
    assert read.turns == read.state
  })
  // Read one after another, no read is older than the one before it.
  let turns = list.map(reads, fn(read) { read.turns })
  assert turns == list.sort(turns, int.compare)
  assert list.length(list.unique(turns)) > 1
}

fn send_until_applied(pushes, id: String) -> Nil {
  case system.send(pushes, contract.id(id), origin.a_test(), Nil) {
    Applied(Nil) -> Nil
    _ -> send_until_applied(pushes, id)
  }
}

/// Read until the state counts `all` turns: the reads in the order made.
fn read_until(
  pushes,
  all: Int,
  reads: List(Snapshot(Int, Timer)),
) -> List(Snapshot(Int, Timer)) {
  let assert Ok(read) = system.read(pushes, contract.partition("one"))
  let reads = [read, ..reads]
  case read.state >= all {
    True -> list.reverse(reads)
    False -> read_until(pushes, all, reads)
  }
}

fn one_to(n: Int) -> List(Int) {
  int.range(from: n, to: 0, with: [], run: fn(acc, i) { [i, ..acc] })
}
