//// What Shire measures. A store reports to one observer, in a process of its
//// own: `observer` is that process and `runtime.observed` names it.
////
//// An event holds no command, answer, message ID or instance key, and no text
//// that a codec, a port or a receiver wrote.
////
//// These have few values, fixed by your code, and are safe as a metric's
//// labels: `context`, the workflow, the kind of call, `ending`, `fault`, and
//// the names in `Spent` and `Conflicts`. `work` is another value for each
//// item. It is for logs only, where `runtime.audit_delivery` and the table
//// of pending work explain it. As a label it would fill a metrics store.
////
//// Events are for measuring and may be lost. The journal is the record.

import gleam/erlang/process.{type Name}
import gleam/option.{type Option}
import gleam/otp/actor
import gleam/otp/supervision
import gleam/time/duration.{type Duration}

pub type Event {
  /// One call of a store that used PostgreSQL, once it had given everything
  /// back.
  Called(
    context: String,
    call: Call,
    ending: Ending,
    /// How many transactions it began. None if it never got a connection.
    attempts: Int,
    conflicts: Conflicts,
    spent: Spent,
  )
  /// A worker counted the third failure of this item and paused it. `fault`
  /// is the name that `Failed` has. The backlog counts it as paused, and
  /// `runtime.quarantined` gives the reason in full.
  Quarantined(context: String, workflow: String, work: String, fault: String)
  /// An event was taken from the queue and had no subscriber. `work` is its
  /// receipt. Nothing is kept for one who subscribes later: see
  /// `event.import_past`.
  Unheard(context: String, event: String, work: String)
  /// A worker started: once for each `supervised` or `start`, and again for
  /// each restart by its supervisor.
  WorkerStarted(context: String)
  /// A page of deliveries ended without an answer, because a process of the
  /// worker's own was killed. What it had not delivered stays pending. A
  /// delivery whose code dies or does not return is no such case: it is a failure
  /// of its item, with the reason `died` or `did not return`.
  PageLost(context: String)
  /// The observer was a thousand events behind, or not running, and this many
  /// were lost.
  Dropped(events: Int)
}

pub type Call {
  Submit(workflow: String)
  /// One attempt to deliver. `late` is by the database's clock, from the
  /// due time to the start of the latest transaction, if there was one.
  Deliver(workflow: String, work: String, late: Option(Duration))
  /// `runtime.read`.
  Read
  /// Everything else: the worker's polls and postponements, audits, counts.
  Upkeep
}

pub type Ending {
  /// Committed now.
  Accepted
  Owed
  /// For a delivery over a link: the other context refused it.
  Refused
  /// Refused because the save broke this constraint, which the decision named
  /// with `workflow.Unless`. Empty if it does not look like a constraint's name.
  RefusedBy(constraint: String)
  /// Answered from the receipt of an earlier turn.
  Repeated
  /// A call that records nothing succeeded.
  Done
  /// Nothing was committed: contention until the call's limit, or a full
  /// queue. `spent` says where the time went.
  Busy
  /// COMMIT got no answer.
  Uncertain
  /// The database is at another release.
  SchemaChanged
  /// Any other `Fault`: its name, with the SQLSTATE or the constraint's name
  /// as the database gives them, or `raised` for an exception. `obsolete` is
  /// no error: the item was replaced or cancelled after the worker read it.
  /// `retry later` is a receiver's answer, and `unanswered` one that gave none
  /// in its time.
  Failed(fault: String)
}

/// Why attempts were run again. One that broke a constraint which the decision
/// named also runs again, once, and is only in `attempts`.
pub type Conflicts {
  Conflicts(
    serialization: Int,
    deadlock: Int,
    /// A lock not given within 750 ms.
    lock: Int,
    /// Another transaction's row or release came between.
    overtaken: Int,
    /// No connection, or one lost before COMMIT.
    connection: Int,
  )
}

/// Where the call's time went, in microseconds, over all attempts. Together
/// they are the whole call.
pub type Spent {
  Spent(
    /// Waiting for earlier turns of the same instance.
    instance: Int,
    /// Waiting for a place in the context.
    place: Int,
    /// Waiting for a connection of the pool, and BEGIN.
    connection: Int,
    /// Statements and your code, with every wait for a lock, and rollbacks.
    running: Int,
    commit: Int,
    /// An outlet's receiver.
    receiver: Int,
    /// Pauses between attempts, and what little is left.
    rest: Int,
  )
}

pub type Message

/// The process that runs `handle`, one event at a time. Start it before the
/// workers. An exception in `handle` is ignored. A slow one loses events,
/// never turns or deliveries.
pub fn observer(
  name: Name(Message),
  handle: fn(Event) -> Nil,
) -> supervision.ChildSpecification(Nil) {
  supervision.worker(fn() { start(name, handle) })
}

@external(erlang, "shire_meter", "start_observer")
fn start(
  name: Name(Message),
  handle: fn(Event) -> Nil,
) -> actor.StartResult(Nil)
