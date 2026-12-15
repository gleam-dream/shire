//// Storage: how a context keeps a partition's state, in tables of its own
//// (on Postgres) or as values (`canton/memory.storage`). The library opens
//// a `Turn` around every load and save; storage never opens one itself.

import canton/contract.{type Name, type Partition}
import gleam/dynamic.{type Dynamic}

/// A context's load and save.
///
/// `load` reads what the turn needs of its partition. `save` receives what
/// the turn decided and writes it; it runs inside the turn's transaction,
/// so what it writes commits with the turn's record, outbox lines and
/// timers, or not at all. A storage holds no rules of its own: the state
/// the changes lead to comes from the context's one decider. It runs on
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
/// context's `evolve` folded over them.
pub type Changed(state, change) {
  Changed(before: state, changes: List(change), after: state)
}

/// What a load is for: one command (load only what it needs), or a query.
pub type Need(command) {
  For(command)
  Whole
}

/// One turn of one partition: its partition and the backend's handle on
/// it (on Postgres, its transaction). Opaque; only the library opens one,
/// always under the partition's lock when it may write.
pub opaque type Turn {
  Turn(context: Name, partition: Partition, native: Dynamic, writable: Bool)
}

/// The partition this turn is of: every load and save of the turn reads
/// and writes this partition only.
pub fn partition(turn: Turn) -> Partition {
  turn.partition
}

/// Internal: a turn of `partition` of `context`, holding the backend's own
/// handle `native`. A turn that is not `writable` serves a query: a save in
/// it must fail.
@internal
pub fn open(
  context context: Name,
  partition partition: Partition,
  native native: Dynamic,
  writable writable: Bool,
) -> Turn {
  Turn(context:, partition:, native:, writable:)
}

/// Internal: the context this turn is of.
@internal
pub fn context(turn: Turn) -> Name {
  turn.context
}

/// Internal: the backend's own handle on this turn.
@internal
pub fn native(turn: Turn) -> Dynamic {
  turn.native
}

/// Internal: whether this turn may write.
@internal
pub fn writable(turn: Turn) -> Bool {
  turn.writable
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
