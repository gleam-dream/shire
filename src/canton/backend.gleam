//// The backend port: the one interface the library's turn and its system
//// are written against. It is internal to backends: an author picks a
//// backend (`canton/memory.backend`) and never calls these fields.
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
//// - Every other operation is its own short transaction, or a read of
////   what is committed. None of them takes a partition's lock.
//// - Time comes only from `now`, the clock the backend was given.
////
//// ## Transactions of one delivery
////
//// Delivering a line writes in two places, in two transactions:
////
//// 1. the receiver's turn, in the RECEIVER's partition, under an id derived
////    from the line and its reader: it commits the receiver's state, its
////    record of that id, and its own lines and timers;
//// 2. then the reader's bookkeeping: `advance` (settled) or `keep_track`
////    (tried again later, or parked), each its own transaction.
////
//// A crash between 1 and 2 leaves the place where it was, so the line is
//// delivered again: the receiver finds the id recorded and answers as
//// the first time, without running anything, and 2 is written then. A
//// crash during 2 is the same. Firing a timer is the same, with
//// `spend` as 2; the id a timer fires under is its instance's own.
////
//// ## On Postgres
////
//// Each operation below says how a Postgres backend realises it, against
//// these tables: `outbox(context, partition, seq, cause, message...)` with
//// a primary key on `(context, partition, seq)`; `places(reader, context,
//// partition, next)`; `timers(context, partition, command, due,
//// generation, status)` with a primary key on `(context, partition,
//// command)`, where an arming is `INSERT ... ON CONFLICT DO UPDATE SET due
//// = excluded.due, generation = timers.generation + 1, status =
//// 'armed'`; `tracks(work, tries, counted, retry_at, last, status, ...)`. A step that several copies may take at once claims its
//// row with `SELECT ... FOR UPDATE SKIP LOCKED` in its own transaction,
//// so a second copy passes over that work instead of waiting on it.

import canton/contract.{type Id, type Name, type Partition}
import canton/work.{
  type LineId, type Reader, type TimerId, type Track, type Work,
}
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
    ///
    /// The lines a commit writes are numbered in the order given, after
    /// the partition's last line, from 1. On Postgres the number is
    /// `max(seq) + 1` of the partition, read inside the turn: the
    /// partition's lock makes it safe.
    turn: fn(Name, Partition, fn(Session) -> #(Ending, Dynamic)) ->
      Result(Dynamic, Failure),
    /// The native handle for a query of a partition: it reads what is
    /// committed, takes no lock, and cannot write.
    query: fn(Name, Partition) -> Dynamic,
    /// For each partition of `source` (or only the partition given), the
    /// first line at or after `reader`'s place there that `filter` keeps,
    /// with what is recorded of its delivery to `reader`; in the order of
    /// the partitions' keys. A reader with no place in a partition starts
    /// at its first line. A read of what is committed.
    ///
    /// Postgres: one query, `SELECT DISTINCT ON (o.partition) ... FROM
    /// outbox o LEFT JOIN places p ... LEFT JOIN tracks t ... WHERE
    /// o.context = $source AND o.seq >= coalesce(p.next, 1) AND <filter>
    /// ORDER BY o.partition, o.seq`.
    heads: fn(Reader, Name, Option(Partition), Filter) ->
      Result(List(Head), Failure),
    /// Move `reader`'s place in the line's partition past the line, never
    /// back: the lines it passes are not offered to `reader` again. Its
    /// own transaction, after the receiver's turn committed.
    ///
    /// Postgres: `INSERT INTO places ... ON CONFLICT DO UPDATE SET next =
    /// greatest(places.next, excluded.next)`. A copy delivering a line
    /// first claims the place's row (`FOR UPDATE SKIP LOCKED`) in this
    /// transaction and holds it across the delivery, so two copies do not
    /// deliver one partition's lines to one reader at once.
    advance: fn(Reader, LineId) -> Result(Nil, Failure),
    /// The armed timers of every partition of `context` due at or before
    /// `at`, with what is recorded of their firing, the earliest due first.
    /// A read of what is committed.
    ///
    /// Postgres: `SELECT ... FROM timers LEFT JOIN tracks ... WHERE context
    /// = $1 AND status = 'armed' AND due <= $2 ORDER BY due`. A copy firing
    /// one claims its row `FOR UPDATE SKIP LOCKED` first.
    due: fn(Name, Timestamp) -> Result(List(Due), Failure),
    /// Mark the timer fired, if this instance is still the armed one;
    /// otherwise do nothing. Its own transaction, after the fired turn
    /// committed.
    ///
    /// Postgres: `UPDATE timers SET status = 'fired' WHERE context = $1
    /// AND partition = $2 AND command = $3 AND generation = $4 AND status
    /// = 'armed'`.
    spend: fn(TimerId) -> Result(Nil, Failure),
    /// What is recorded of the tries of a piece of work, if anything.
    ///
    /// Postgres: `SELECT ... FROM tracks WHERE work = $1`.
    track: fn(Work) -> Result(Option(Track), Failure),
    /// Record what is known of the tries of a piece of work, replacing
    /// what was. Its own transaction.
    ///
    /// Postgres: `INSERT INTO tracks ... ON CONFLICT (work) DO UPDATE`.
    keep_track: fn(Work, Track) -> Result(Nil, Failure),
    /// Every piece of work set aside, parked or skipped, with its track,
    /// in the order they were last recorded.
    ///
    /// Postgres: `SELECT ... FROM tracks WHERE status <> 'open' ORDER BY
    /// recorded_at`.
    set_aside: fn() -> Result(List(#(Work, Track)), Failure),
    /// Every line of `source` that `filter` keeps, whatever any reader's
    /// place, in the order of the partitions' keys and then of the lines.
    ///
    /// Postgres: `SELECT ... FROM outbox WHERE context = $1 AND <filter>
    /// ORDER BY partition, seq`.
    scan: fn(Name, Filter) -> Result(List(Stored), Failure),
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
    /// This partition's timer row of a written command, read in the turn.
    timer: fn(String) -> Result(Option(Timer), Failure),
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

/// A line as committed, with its identity.
pub type Stored {
  Stored(id: LineId, cause: Id, message: Message)
}

/// A line offered to a reader, and what is recorded of its delivery to
/// that reader.
pub type Head {
  Head(line: Stored, track: Option(Track))
}

/// Which lines a reader reads.
pub type Filter {
  /// Facts of these kinds, each at its version.
  Facts(kinds: List(#(String, Int)))
  /// Tells, to any context.
  Tells
  /// Asks, answers and calls: the lines no reader delivers yet.
  Unrouted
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

/// Whether `filter` keeps a message.
pub fn keeps(filter: Filter, message: Message) -> Bool {
  case filter, message {
    Facts(kinds), Fact(kind:, version:, ..) ->
      kinds_contain(kinds, kind, version)
    Tells, Tell(..) -> True
    Unrouted, Ask(..) | Unrouted, Answer(..) | Unrouted, Call(..) -> True
    _, _ -> False
  }
}

fn kinds_contain(
  kinds: List(#(String, Int)),
  kind: String,
  version: Int,
) -> Bool {
  case kinds {
    [] -> False
    [#(k, v), ..] if k == kind && v == version -> True
    [_, ..rest] -> kinds_contain(rest, kind, version)
  }
}

/// A change a turn makes to its partition's timers. A timer is named by
/// the command it fires, as written by its inbox's codec.
pub type TimerChange {
  /// Arm the timer of `command` to fire at `due`: its next instance, whether
  /// or not it was armed, fired or disarmed before.
  Arm(command: String, due: Timestamp)
  /// Disarm the timer of `command`. Disarming a command that has no timer
  /// does nothing.
  Disarm(command: String)
}

/// A timer row of a partition: the command it fires, when, its last
/// instance (the number of times it was armed), and whether it will fire.
pub type Timer {
  Timer(command: String, due: Timestamp, generation: Int, status: TimerStatus)
}

/// A due timer, offered to fire, and what is recorded of its firing.
pub type Due {
  Due(timer: TimerId, due: Timestamp, track: Option(Track))
}

/// Whether a timer will fire.
pub type TimerStatus {
  Armed
  Disarmed
  /// Spent: its command was applied, or a person skipped it. It does not
  /// fire again.
  Fired
}

/// Why an operation has no result from the backend.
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
