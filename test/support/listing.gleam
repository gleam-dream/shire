//// Test support: a system's listings, which every test here expects the
//// store to answer.

import canton/system.{
  type ParkedWork, type SkippedWork, type System, type Unrouted,
}
import canton/work.{type Work}
import support/origin.{type Origin}

pub fn pending(system: System(Origin)) -> List(Work) {
  let assert Ok(pending) = system.pending(system)
  pending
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
