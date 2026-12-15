//// Test support: a system's listings, which every test here expects the
//// store to answer.

import canton/system.{
  type ParkedWork, type SkippedWork, type System, type Unrouted,
}
import canton/work.{type Work}

pub fn pending(system: System) -> List(Work) {
  let assert Ok(pending) = system.pending(system)
  pending
}

pub fn settle(system: System) -> Int {
  let assert Ok(performed) = system.settle(system)
  performed
}

pub fn parked(system: System) -> List(ParkedWork) {
  let assert Ok(parked) = system.parked(system)
  parked
}

pub fn skipped(system: System) -> List(SkippedWork) {
  let assert Ok(skipped) = system.skipped(system)
  skipped
}

pub fn unrouted(system: System) -> List(Unrouted) {
  let assert Ok(unrouted) = system.unrouted(system)
  unrouted
}
