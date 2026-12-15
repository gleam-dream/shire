//// A listing never hides a store failure behind an empty list.

import canton/backend.{type Backend, Backend, StoreDown}
import canton/memory
import canton/system.{StoreError}
import gleam/time/timestamp
import support/counter
import support/origin.{type Origin}
import support/rig.{type Rig}
import support/tabs

/// A system of tabs heard by a counter, on a backend whose reads of
/// the system's bookkeeping all fail.
fn down(rig: Rig) -> system.System(Origin) {
  let inner = rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(0)))
  let failure = StoreDown("the store is away")
  let backend =
    Backend(
      ..inner,
      heads: fn(_, _) { Error(failure) },
      due: fn(_, _) { Error(failure) },
      set_aside: fn() { Error(failure) },
      unread: fn(_, _) { Error(failure) },
    )
  start(rig, backend)
}

fn start(rig: Rig, backend: Backend) -> system.System(Origin) {
  let #(plan, _) =
    system.system(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, tabs.initial(), tabs.decider()),
    ))
  let #(plan, _) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, counter.initial(), counter.decider("counter")),
      ),
    )
  let assert Ok(started) = system.start(plan, on: backend)
  started
}

pub fn every_listing_surfaces_a_store_failure_test() {
  use rig <- rig.each()
  let started = down(rig)
  let error = StoreError("the store is away")
  assert system.pending(started) == Error(error)
  assert system.settle(started) == Error(error)
  assert system.parked(started) == Error(error)
  assert system.skipped(started) == Error(error)
  assert system.unrouted(started) == Error(error)
}

pub fn a_store_that_answers_lists_nothing_when_there_is_nothing_test() {
  use rig <- rig.each()
  let started =
    start(
      rig,
      rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(0))),
    )
  assert system.pending(started) == Ok([])
  assert system.settle(started) == Ok(0)
  assert system.parked(started) == Ok([])
  assert system.skipped(started) == Ok([])
  assert system.unrouted(started) == Ok([])
}
