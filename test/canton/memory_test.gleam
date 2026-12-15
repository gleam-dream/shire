//// The memory backend's own parts: its clock and its snapshot. What every
//// backend promises is tested in `port_test`.

import canton/backend
import canton/contract
import canton/memory
import gleam/dynamic
import gleam/time/duration
import gleam/time/timestamp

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
  assert memory.snapshot(of: not_memory, context: tabs(), partition: t1())
    == Error(memory.NotMemory)
}
