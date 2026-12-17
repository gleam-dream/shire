//// The backend under test: the memory backend, for the scenarios under
//// `conformance/`. A backend's own package runs the same scenarios with a
//// module of this name and these functions of its own.

import canton/backend.{type Backend}
import canton/contract.{type Name, type Partition}
import canton/memory
import canton/storage.{type Storage}
import gleam/result

/// A backend a scenario runs on.
pub opaque type Rig {
  Memory
}

/// Run `body` on the backend under test.
pub fn each(body: fn(Rig) -> a) -> Nil {
  body(Memory)
  Nil
}

/// The memory backend, for a run to compare with.
pub fn memory() -> Rig {
  Memory
}

/// The rig's name: its backend's kind.
pub fn name(_rig: Rig) -> String {
  memory.kind
}

/// A fresh backend of the rig, on the manual clock `clock`.
pub fn backend(_rig: Rig, clock: memory.Clock) -> Backend {
  memory.backend(clock)
}

/// A storage of the rig that keeps any state, from the state `initial`
/// names for each partition.
pub fn storage(
  _rig: Rig,
  initial: fn(Partition) -> state,
) -> Storage(state, command, change) {
  memory.storage(initial)
}

/// What a partition of a context holds outside its storage, as committed.
pub fn snapshot(
  _rig: Rig,
  of backend: Backend,
  context context: Name,
  partition partition: Partition,
) -> Result(memory.Snapshot, String) {
  memory.snapshot(of: backend, context:, partition:)
  |> result.replace_error("not a memory backend")
}
