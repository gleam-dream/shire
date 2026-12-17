//// Test support: the parts of one read of a partition (`system.read`) a
//// test looks at alone.

import canton/contract.{type Partition}
import canton/storage.{type LoadError}
import canton/system.{type Armed, type Context}
import gleam/result

/// A partition's state, as one read finds it.
pub fn state(
  ctx: Context(state, command, signal, answer, refusal, origin),
  partition: Partition,
) -> Result(state, LoadError) {
  system.read(ctx, partition) |> result.map(fn(read) { read.state })
}

/// A partition's armed timers, as one read finds them.
pub fn armed(
  ctx: Context(state, command, signal, answer, refusal, origin),
  partition: Partition,
) -> Result(List(Armed(signal)), LoadError) {
  system.read(ctx, partition) |> result.map(fn(read) { read.armed })
}
