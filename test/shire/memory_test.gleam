//// The memory backend's own parts: its clock, its snapshot and its stop.
//// What every backend promises is tested in `port_test`.

import gleam/dynamic
import gleam/option.{None}
import gleam/time/duration
import gleam/time/timestamp
import shire/backend.{Commit, Decided, Line, Rollback, WasApplied}
import shire/contract
import shire/memory
import shire/storage

fn start() -> timestamp.Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

fn tabs() {
  contract.name("tabs")
}

fn t1() {
  contract.partition("t1")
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

pub fn a_snapshot_is_only_of_a_memory_backend_test() {
  let not_memory =
    backend.Backend(
      ..memory.backend(memory.clock(at: start())),
      native: dynamic.nil(),
    )
  assert memory.snapshot(of: not_memory, state_machine: tabs(), partition: t1())
    == Error(memory.NotMemory)
}

pub fn a_stopped_backend_is_a_store_that_is_down_test() {
  let backend = memory.backend(memory.clock(at: start()))
  let fact = backend.Fact(of: tabs(), kind: "a", body: "1")
  let run = fn(ending) {
    backend.turn(
      tabs(),
      t1(),
      backend.Entry(contract.id("c1"), backend.Unguarded),
      fn(_) { #(ending, dynamic.nil()) },
    )
  }
  let record =
    Decided(
      id: contract.id("c1"),
      command: "d-c1",
      outcome: WasApplied(""),
      source: backend.Direct("a test|it commits"),
      at: start(),
    )
  let assert Ok(_) =
    run(
      Commit(
        record:,
        lines: [Line(contract.id("c1"), fact)],
        timers: [],
        owes: None,
        settled: [],
      ),
    )
  assert memory.stop(backend) == Ok(Nil)
  let assert Error(backend.StoreDown(_)) = backend.contents(tabs(), None)
  let assert Error(backend.Unanswered(_)) = run(Rollback)
  // Stopping it again does nothing more.
  assert memory.stop(backend) == Ok(Nil)
}

pub fn a_memory_storage_starts_each_partition_as_its_initial_names_it_test() {
  let backend = memory.backend(memory.clock(at: start()))
  let kept =
    memory.storage(fn(partition) { contract.partition_text(partition) })
  let assert Ok(#(loaded, _)) =
    backend.query(tabs(), t1(), fn(native) {
      let turn = backend.storage_turn(on: backend, partition: t1(), native:)
      as_dynamic(kept.load(turn, storage.Whole))
    })
  assert loaded == as_dynamic(Ok("t1"))
}

@external(erlang, "gleam_stdlib", "identity")
fn as_dynamic(value: a) -> dynamic.Dynamic
