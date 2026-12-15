//// The work a started system performs, as data: delivering an outbox line
//// to whoever reads it, and firing a timer. Every value here compares with
//// `==`, so a caller can pick any piece of work, keep it, and perform it
//// again later. Also what is recorded of the tries of each piece of work.

import canton
import canton/contract.{type Name, type Partition}
import gleam/option.{type Option}
import gleam/time/timestamp.{type Timestamp}

/// One piece of work.
pub type Work {
  /// Deliver the outbox line `line` to `reader`.
  Deliver(reader: Reader, line: LineId)
  /// Fire the timer `timer` in its partition.
  Fire(timer: TimerId)
}

/// Who reads a context's outbox, keeping its own place in each of the
/// context's partitions.
pub type Reader {
  /// The context `name`, which hears facts of the line's context.
  Listener(name: Name)
  /// The relay of tells, which delivers each tell to the context it
  /// addresses.
  Teller
}

/// An outbox line: the `seq`th line written in `partition` of `of`,
/// counted from 1. Lines of one partition are read in this order.
pub type LineId {
  LineId(of: Name, partition: Partition, seq: Int)
}

/// A timer as armed once. A timer of `partition` of `of` is the command it
/// fires, as its inbox's codec writes it: two timers of a partition are the
/// same timer exactly when their written commands are equal. Each arming
/// of a timer is its next instance, counted from 1: arming the command
/// again, even after it fired or was disarmed, makes the instance after,
/// and only the last instance armed can fire.
pub type TimerId {
  TimerId(of: Name, partition: Partition, command: String, generation: Int)
}

/// Why a try of a piece of work did not settle it.
pub type Why {
  /// The receiver refused it, and nobody is owed the refusal. The refusal
  /// is as the receiver's codec wrote it.
  Refused(refusal: String)
  /// The receiver recorded other content under the id this work runs as.
  Conflict
  /// The receiver wrote nothing.
  NotWritten(why: canton.NotWritten)
  /// The receiver may or may not have written it.
  Unknown(reason: String)
  /// A tell addresses a context that is not in the system.
  NoSuchContext(name: Name)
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
    last: Option(Why),
    status: Status,
  )
}

/// Whether a piece of work is offered.
pub type Status {
  /// Offered, once its `retry_at` has passed.
  Open
  /// Set aside for a person since `since`, for `why`.
  Parked(why: Why, since: Timestamp)
  /// Passed over by the person `by`, for the reason `because`, at `at`.
  Skipped(by: String, because: String, at: Timestamp)
}
