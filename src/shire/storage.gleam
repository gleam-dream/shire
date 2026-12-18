//// Storage: how a state machine keeps a partition's state: as one document of
//// text on any backend (`document`), in the backend's own store (in
//// tables of its own, on a database) or as values
//// (`shire/memory.storage`); or, for a state machine that keeps no state, by
//// writing each turn's changes (`writes`). The library opens a `Turn`
//// around every load and save; storage never opens one itself.

import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option, None, Some}
import gleam/result
import shire/contract.{type Codec, type Partition}

/// A state machine's load and save.
///
/// `load` reads what the turn needs of its partition. `save` receives what
/// the turn decided and writes it; it runs inside the turn's transaction,
/// so what it writes commits with the turn's record, outbox lines and
/// timers, or not at all. A storage holds no rules of its own: the state
/// the changes lead to comes from the state machine's one `evolve`. It runs on
/// the kind of backend `runs_on` names, whose turns it can load and save
/// in: a system on another kind does not start.
pub type Storage(state, command, change) {
  Storage(
    runs_on: String,
    load: fn(Turn, Need(command)) -> Result(state, LoadError),
    save: fn(Turn, Changed(state, change)) -> Result(Nil, SaveError),
  )
}

/// What a turn decided, for its storage to write: the state as `load`
/// gave it, the changes, in order, and the state they lead to, the
/// state machine's `evolve` folded over them.
pub type Changed(state, change) {
  Changed(before: state, changes: List(change), after: state)
}

/// What a load is for: one command (load only what it needs), or a query.
pub type Need(command) {
  For(command)
  Whole
}

/// The `runs_on` of a storage that runs on any backend: a `document`, or
/// a `writes` that needs nothing of a backend of its own.
pub const any_backend = "any"

/// One turn of one partition: its partition, the backend's handle on it
/// (on a database, its transaction) and the partition's document there.
/// Opaque; only the library opens one, always under the partition's lock
/// when it may write.
pub opaque type Turn {
  Turn(partition: Partition, native: Dynamic, document: Document)
}

/// A partition's one document, as a backend keeps it for a turn or a
/// query: the text last written, if any; whether it may be written (a
/// query's may not); and the writing of a new one, which commits with the
/// turn. What a backend gives for each turn (`backend.Backend.document`).
pub type Document {
  Document(
    read: fn() -> Result(Option(String), LoadError),
    writable: Bool,
    write: fn(String) -> Result(Nil, SaveError),
  )
}

/// A storage that keeps a partition's whole state as one document, the
/// text `codec` writes, on whichever backend the system starts on: `save`
/// writes the state the turn's changes lead to, and a turn that changes
/// nothing writes nothing. A partition with no document is in the state
/// `initial` names for it.
pub fn document(
  codec codec: Codec(state),
  initial initial: fn(Partition) -> state,
) -> Storage(state, command, change) {
  Storage(
    runs_on: any_backend,
    load: fn(turn, _need) {
      use found <- result.try(turn.document.read())
      case found {
        None -> Ok(initial(turn.partition))
        Some(text) ->
          codec.decode(text)
          |> result.map_error(fn(error) { Unreadable(error.reason) })
      }
    },
    save: fn(turn, changed: Changed(state, change)) {
      case turn.document.writable, changed.changes {
        False, _ -> Error(SaveFailed("a query cannot save"))
        True, [] -> Ok(Nil)
        True, _ -> turn.document.write(codec.encode(changed.after))
      }
    },
  )
}

/// The storage of a state machine that keeps no state (with
/// `shire.keeps_nothing` for its `evolve`): nothing is loaded, and each turn's
/// changes are written by `write`, in the turn. It runs on the kind of backend
/// `runs_on` names, whose turns `write` can write in.
pub fn writes(
  runs_on runs_on: String,
  write write: fn(Turn, List(change)) -> Result(Nil, SaveError),
) -> Storage(Nil, command, change) {
  Storage(runs_on:, load: fn(_turn, _need) { Ok(Nil) }, save: fn(turn, changed) {
    write(turn, changed.changes)
  })
}

/// The partition this turn is of: every load and save of the turn reads
/// and writes this partition only.
pub fn partition(turn: Turn) -> Partition {
  turn.partition
}

/// Internal: a turn of `partition`, holding the backend's own handle
/// `native`, which says whether it may write: a save in a query's must
/// fail; and the partition's `document` there.
@internal
pub fn open(
  partition partition: Partition,
  native native: Dynamic,
  document document: Document,
) -> Turn {
  Turn(partition:, native:, document:)
}

/// Internal: the backend's own handle on this turn.
@internal
pub fn native(turn: Turn) -> Dynamic {
  turn.native
}

/// Why a load gave no state. Nothing is decided on a load that failed.
pub type LoadError {
  /// The store did not answer the read, or refused it.
  LoadFailed(reason: String)
  /// A stored value did not decode. A code fix or a migration resolves it,
  /// never the command.
  Unreadable(reason: String)
}

/// Why a save wrote nothing. The turn writes nothing either.
pub type SaveError {
  SaveFailed(reason: String)
}
