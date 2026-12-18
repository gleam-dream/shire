//// The work a started system performs, as data: delivering an outbox line
//// to whoever reads it, firing a timer, and performing an outside call. Every value here compares with
//// `==`, so a caller can pick any piece of work, keep it, and perform it
//// again later. Also what is recorded of the tries of each piece of work.

import gleam/option.{type Option, None}
import gleam/time/timestamp.{type Timestamp}
import shire
import shire/contract.{type Id, type Name, type Partition}

/// Where a direct command is recorded: in `partition` of the state machine
/// `of`, under the caller's id `id`. A direct command is the root of everything
/// that comes of it: every record, line and timer names the direct command at
/// its root, and the record of the root holds its origin.
pub type Root {
  Root(of: Name, partition: Partition, id: Id)
}

/// Where a record, a line or a timer stands in what came of a direct
/// command: the command at its `root`, and its `depth`, how many turns
/// down from where its chain began, at an arrival from outside the system:
/// the direct command, a person's action, a timer that waited for the
/// clock, or an outside call's result.
pub type Chain {
  Chain(root: Root, depth: Int)
}

/// The chain one turn further down.
pub fn next(chain: Chain) -> Chain {
  Chain(..chain, depth: chain.depth + 1)
}

/// One piece of work.
pub type Work {
  /// Deliver the outbox line `line` to the state machine `reader`, which reads
  /// it: a fact it hears, or a line addressed to it. Each state machine keeps
  /// its own place in each source partition, and reads its lines in order.
  Deliver(reader: Name, line: LineId)
  /// Fire the timer `timer` in its partition.
  Fire(timer: TimerId)
  /// Perform the outside call written as the line `call`, for the state machine
  /// and partition that made it, and store its result as the call's
  /// answer, a line the calling partition then reads. Each call is its own
  /// piece of work: a call begun never holds back another, of its
  /// partition or any.
  Call(call: LineId)
}

/// An outbox line: the `seq`th line written in `partition` of `of`,
/// counted from 1. Lines of one partition are read in this order.
pub type LineId {
  LineId(of: Name, partition: Partition, seq: Int)
}

/// A timer as armed once. A timer of `partition` of `of` is a value of its
/// state machine's timer type: two are the same timer exactly when they are
/// equal values. Its row is kept under `signal`, the timer as its
/// state machine's codec wrote it when the row was armed; arming the timer
/// after its codec writes it anew arms it under the new text and disarms the
/// old row. Each arming of a row is its next instance, counted from 1: arming
/// it again, even after it fired or was disarmed, makes the instance after, and
/// only the last instance armed can fire.
pub type TimerId {
  TimerId(of: Name, partition: Partition, signal: String, generation: Int)
}

/// Why a try of a piece of work did not settle it.
pub type Why(refusal) {
  /// The receiver refused a command told to it, and nobody is owed the
  /// refusal: as the receiver's codec wrote it (`Why(String)`, as kept), or
  /// as the receiver's own type (`system.parked_in`).
  Refused(refusal: refusal)
  /// The receiver set something it heard, or a timer, aside for a person,
  /// `because`: it cannot take it.
  SetAside(because: String)
  /// The receiver recorded other content under the id this work runs as.
  Conflict
  /// The receiver wrote nothing.
  NotWritten(why: shire.NotWritten)
  /// The receiver may or may not have written it.
  Unknown(why: shire.Unknown)
  /// The line answers the ask `ask`, which its reader never made: no line
  /// of the reader is that ask, or it asked another state machine or another
  /// partition than the one that answered.
  NoSuchAsk(ask: LineId)
  /// The message is `depth` turns down its chain, past the system's
  /// `deepest`: nothing ran. A person skips it, which ends the chain, or
  /// retries it under a system that declares a greater depth.
  TooDeep(depth: Int)
}

/// What is recorded of the tries of one piece of work.
pub type Track {
  Track(
    /// Every try that did not settle it.
    tries: Int,
    /// The tries that count towards parking it: those that fail the same
    /// way every time.
    counted: Int,
    /// Not tried again before this time, by the backend's clock.
    retry_at: Option(Timestamp),
    /// Why the last try did not settle it.
    last: Option(Why(String)),
    status: Status,
  )
}

/// The track of work never tried.
pub const untried =
  Track(tries: 0, counted: 0, retry_at: None, last: None, status: Open)

/// Whether a piece of work is offered.
pub type Status {
  /// Offered, once its `retry_at` has passed.
  Open
  /// Set aside for a person since `since`, for `why`.
  Parked(why: Why(String), since: Timestamp)
  /// Passed over by the person `by`, for the reason `because`, at `at`.
  Skipped(by: String, because: String, at: Timestamp)
}
