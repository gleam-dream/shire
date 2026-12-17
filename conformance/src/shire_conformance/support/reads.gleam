//// Test support: the parts of one read of a partition (`system.read`) a
//// test looks at alone.

import gleam/result
import shire/contract.{type Partition}
import shire/storage.{type LoadError}
import shire/system.{type Armed, type Machine}

/// A partition's state, as one read finds it.
pub fn state(
  machine: Machine(state, command, signal, answer, refusal, origin),
  partition: Partition,
) -> Result(state, LoadError) {
  system.read(machine, partition) |> result.map(fn(read) { read.state })
}

/// A partition's armed timers, as one read finds them.
pub fn armed(
  machine: Machine(state, command, signal, answer, refusal, origin),
  partition: Partition,
) -> Result(List(Armed(signal)), LoadError) {
  system.read(machine, partition) |> result.map(fn(read) { read.armed })
}
