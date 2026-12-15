//// The backend port: the one interface the library's turn is written
//// against. It is internal to backends: an author picks a backend
//// (`canton/memory.backend`) and never calls these fields.
////
//// What a backend promises:
////
//// - `turn` runs one turn of one partition of one context under that
////   partition's lock: a second turn of the same partition, from any
////   caller, waits until this one ends. A turn touches only its own
////   partition.
//// - Everything a turn writes commits atomically or not at all: what the
////   context's storage wrote through the session's native handle, the
////   record of the command, the outbox lines, and the timer changes.
//// - Time comes only from `now`, the clock the backend was given.

import canton/contract.{type Id, type Name, type Partition}
import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option}
import gleam/time/timestamp.{type Timestamp}

/// A backend, as the library uses it.
pub type Backend {
  Backend(
    /// The backend's own handle, read only by the backend's own module.
    native: Dynamic,
    /// The backend's clock.
    now: fn() -> Timestamp,
    /// Take the partition's lock, open its transaction and run `work` with
    /// the turn's session. Then end it as `work` says: `Commit` writes the
    /// ending's record, lines and timers with what storage wrote, in one
    /// transaction; `Rollback` writes nothing at all. The value `work`
    /// returns beside its ending passes through untouched: it is how the
    /// turn above the port carries its typed result out.
    turn: fn(Name, Partition, fn(Session) -> #(Ending, Dynamic)) ->
      Result(Dynamic, Failure),
    /// The native handle for a query of a partition: it reads what is
    /// committed, takes no lock, and cannot write.
    query: fn(Name, Partition) -> Dynamic,
  )
}

/// One open turn, under its partition's lock.
pub type Session {
  Session(
    /// The backend's handle on this turn (on Postgres, its transaction),
    /// for the context's storage.
    native: Dynamic,
    /// What this partition recorded before under this id.
    recorded: fn(Id) -> Result(Option(Record), Failure),
  )
}

/// How a turn ends.
pub type Ending {
  /// Write the record, the lines in order and the timer changes in order,
  /// with what storage wrote, and commit.
  Commit(record: Record, lines: List(Line), timers: List(TimerChange))
  /// Write nothing.
  Rollback
}

/// What a partition recorded for one command id: the digest of the
/// command's encoding, and its outcome.
pub type Record {
  Record(id: Id, digest: String, outcome: Outcome)
}

/// A recorded outcome.
pub type Outcome {
  WasApplied
  /// Refused, with the refusal as its codec wrote it.
  WasRefused(refusal: String)
}

/// One line of a partition's outbox: a message a committed turn owes, and
/// the id of the command whose turn wrote it.
pub type Line {
  Line(cause: Id, message: Message)
}

/// What a line carries and where it goes. Bodies are written with their
/// handle's codec.
pub type Message {
  /// A fact of `of`'s topic `kind`, at `version`, about `about`.
  Fact(of: Name, kind: String, version: Int, about: Partition, body: String)
  /// A command for `partition` of the context `to`, at inbox `version`.
  Tell(to: Name, version: Int, partition: Partition, body: String)
  /// The same, with an answer owed back to the line's partition.
  Ask(to: Name, version: Int, partition: Partition, body: String)
  /// The answer to the ask `ask`, for `partition` of `to`.
  Answer(to: Name, partition: Partition, ask: Id, body: String)
  /// A call of the outside system `outside`.
  Call(outside: String, body: String)
}

/// A change a turn makes to its partition's timers.
pub type TimerChange {
  /// Arm `key` to fire `body`, an encoded command of the partition, at
  /// `due`. Arming an armed key replaces it.
  Arm(key: String, due: Timestamp, body: String, cause: Id)
  /// Disarm `key`. Disarming a key that has no timer does nothing.
  Disarm(key: String)
}

/// A timer row of a partition.
pub type Timer {
  Timer(
    key: String,
    due: Timestamp,
    body: String,
    cause: Id,
    status: TimerStatus,
  )
}

/// Whether a timer will fire.
pub type TimerStatus {
  Armed
  Disarmed
}

/// Why a turn has no ending from the backend.
pub type Failure {
  /// The partition's lock was not taken in time: nothing was written.
  LockNotTaken
  /// The store did not answer before anything was committed: nothing was
  /// written.
  StoreDown(reason: String)
  /// The commit was sent and its answer lost: it may have been written.
  OutcomeUnknown(reason: String)
  /// The turn's work crashed: the transaction was rolled back.
  TurnCrashed(reason: String)
}
