//// Test support: a system's listings, which every test here expects the
//// store to answer.

import canton/system.{
  type ParkedWork, type SkippedWork, type System, type Unrouted,
}
import canton/work.{type Work}
import canton_conformance/support/origin.{type Origin}

pub fn pending(system: System(Origin)) -> List(Work) {
  let assert Ok(pending) = system.pending(system, at_most: 1000)
  pending
}

/// Perform a piece of work as a driver does: offered by `pending` first,
/// which claims it for this copy, then performed.
pub fn perform(system: System(Origin), work: Work) -> system.Done {
  let _ = system.pending(system, at_most: 1000)
  system.perform(system, work)
}

pub fn settle(system: System(Origin)) -> Int {
  let assert Ok(performed) = system.settle(system)
  performed
}

pub fn parked(system: System(Origin)) -> List(ParkedWork(String)) {
  let assert Ok(parked) = system.parked(system)
  parked
}

pub fn skipped(system: System(Origin)) -> List(SkippedWork) {
  let assert Ok(skipped) = system.skipped(system)
  skipped
}

pub fn unrouted(system: System(Origin)) -> List(Unrouted) {
  let assert Ok(unrouted) = system.unrouted(system)
  unrouted
}
