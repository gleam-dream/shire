//// The backend under test, as the scenarios run on it: a fresh backend on
//// a manual clock, sharing nothing with any made before; a storage on
//// that kind of backend that keeps any state; and what a partition holds
//// outside its storage, as committed.
////
//// The memory backend is one rig (`memory`); a backend of its own package
//// makes its rig with `new`, and its test suite runs every scenario on
//// it (`canton_conformance.tests`).

import canton/backend.{type Backend}
import canton/contract.{
  type Codec, type Name, type Partition, Codec, DecodeError,
}
import canton/memory
import canton/storage.{type Storage}
import gleam/result
import gleam/time/timestamp

/// A backend the scenarios run on.
pub opaque type Rig {
  Rig(
    kind: String,
    make: fn(memory.Clock) -> Backend,
    keeps: Keeping,
    inspect: fn(Backend, Name, Partition) -> Result(memory.Snapshot, String),
  )
}

/// How a rig's storage keeps a state: the memory backend keeps values as
/// they are; any other keeps each partition's state as one document.
type Keeping {
  Values
  Documents
}

/// The memory backend.
pub fn memory() -> Rig {
  Rig(
    kind: memory.kind,
    make: memory.backend,
    keeps: Values,
    inspect: fn(backend, context, partition) {
      memory.snapshot(of: backend, context:, partition:)
      |> result.replace_error("not a memory backend")
    },
  )
}

/// A backend of another package: `backend` makes a fresh one on the
/// manual clock given, sharing nothing with any made before, and
/// `snapshot` reads, as committed, what a partition of a context holds
/// outside its storage. The rig's name is its backends' kind, and its
/// storage keeps each partition's state as a document
/// (`storage.document`).
pub fn new(
  backend make: fn(memory.Clock) -> Backend,
  snapshot inspect: fn(Backend, Name, Partition) ->
    Result(memory.Snapshot, String),
) -> Rig {
  let kind = make(memory.clock(at: timestamp.from_unix_seconds(0))).kind
  Rig(kind:, make:, keeps: Documents, inspect:)
}

/// The rig's name: its backend's kind.
pub fn name(rig: Rig) -> String {
  rig.kind
}

/// A fresh backend of the rig, on the manual clock `clock`.
pub fn backend(rig: Rig, clock: memory.Clock) -> Backend {
  rig.make(clock)
}

/// A storage of the rig that keeps any state, from the state `initial`
/// names for each partition: values on memory, a document on any other.
pub fn storage(
  rig: Rig,
  initial: fn(Partition) -> state,
) -> Storage(state, command, change) {
  case rig.keeps {
    Values -> memory.storage(initial)
    Documents -> storage.document(codec: term(), initial:)
  }
}

/// What a partition of a context holds outside its storage, as committed.
pub fn snapshot(
  rig: Rig,
  of backend: Backend,
  context context: Name,
  partition partition: Partition,
) -> Result(memory.Snapshot, String) {
  rig.inspect(backend, context, partition)
}

fn term() -> Codec(a) {
  Codec(encode: encode_term, decode: fn(text) {
    decode_term(text) |> result.replace_error(DecodeError("not a term"))
  })
}

@external(erlang, "canton_conformance_ffi", "encode_term")
fn encode_term(value: a) -> String

@external(erlang, "canton_conformance_ffi", "decode_term")
fn decode_term(text: String) -> Result(a, Nil)
