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
////   what is committed. None of them takes a partition's lock. A write
////   whose answer was lost may have been done (`StoreDown`); each is
////   idempotent, so doing it again is safe.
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
//// crash during 2 is the same. Firing a timer has no 2: its turn spends
//// the timer's instance in its own commit (`Spend`), so a timer whose
//// firing committed is never offered again, and is not armed.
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
//// 'armed'`; `tracks(work, tries, counted, retry_at, last, status, ...)`.
////
//// ## Copies
////
//// Nothing is claimed: two copies of a service on one backend may take
//// the same step at once. Each piece of work still applies once, by the
//// id its turn runs under, and its bookkeeping only moves forward (a place
//// never moves back, a timer's instance is spent once). What two copies
//// at once cost is work done twice: the second copy's turn, which finds
//// the id recorded and runs no rules; an outside call performed twice,
//// whose second result is dropped; and a try recorded from the same track
//// by both, so counted once, which delays parking and never hastens it.

import canton
import canton/contract.{type Id, type Name, type Partition, type Reply}
import canton/work.{
  type LineId, type Root, type TimerId, type Track, type Work, Root,
}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option}
import gleam/time/timestamp.{type Timestamp}

/// A backend, as the library uses it.
pub type Backend {
  Backend(
    /// The backend's own handle, read only by the backend's own module.
    native: Dynamic,
    /// Which backend this is (`memory.kind`, `postgres.kind`): a storage
    /// runs on one kind of backend only (`storage.Storage.runs_on`).
    kind: String,
    /// The backend's clock.
    now: fn() -> Timestamp,
    /// Whether the tables of `context` are installed as this backend
    /// expects them: checked once, when a system starts.
    ///
    /// Postgres: `SELECT version FROM <schema>.canton_version`.
    installation: fn(Name) -> Result(Installation, Failure),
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
    /// What a partition of a context recorded under an id, as committed,
    /// outside any turn: how a call whose result already applied is not
    /// performed again.
    ///
    /// Postgres: `SELECT ... FROM records WHERE (context, partition, id) =
    /// ($1, $2, $3)`.
    recorded: fn(Name, Partition, Id) -> Result(Option(Record), Failure),
    /// For each partition of the reading's source (or only the partition
    /// given), the first line at or after the reader's place there that
    /// the reader reads (`reads`), with what is recorded of its delivery to
    /// the reader; in the order of the partitions' keys. A reader with no
    /// place in a partition starts at its first line. A read of what is
    /// committed.
    ///
    /// Postgres: one query, `SELECT DISTINCT ON (o.partition) ... FROM
    /// outbox o LEFT JOIN places p ON (p.reader, p.context, p.partition) =
    /// ($reader, o.context, o.partition) LEFT JOIN tracks t ... WHERE
    /// o.context = $source AND o.seq >= coalesce(p.next, 1) AND ((o.kind =
    /// 'fact' AND (o.fact_kind, o.version) IN <kinds>) OR (o.kind IN
    /// ('tell', 'ask', 'answer') AND o.addressee = $reader)) ORDER BY
    /// o.partition, o.seq`.
    heads: fn(Reading, Option(Partition)) -> Result(List(Head), Failure),
    /// Move the place of the context `reader` in the line's source
    /// partition past the line, never back: the lines it passes are not offered to `reader` again. Its
    /// own transaction, after the receiver's turn committed.
    ///
    /// Postgres: `INSERT INTO places ... ON CONFLICT DO UPDATE SET next =
    /// greatest(places.next, excluded.next)`.
    advance: fn(Name, LineId) -> Result(Nil, Failure),
    /// The line `id`, as committed, if there is one: how a reader finds
    /// the ask an answer answers.
    ///
    /// Postgres: `SELECT ... FROM outbox WHERE (context, partition, seq) =
    /// ($1, $2, $3)`.
    line: fn(LineId) -> Result(Option(Stored), Failure),
    /// The armed timers of every partition of `context` due at or before
    /// `at`, with what is recorded of their firing, the earliest due first.
    /// A read of what is committed.
    ///
    /// Postgres: `SELECT ... FROM timers LEFT JOIN tracks ... WHERE context
    /// = $1 AND status = 'armed' AND due <= $2 ORDER BY due`.
    due: fn(Name, Timestamp) -> Result(List(Due), Failure),
    /// What is recorded of the tries of a piece of work, if anything.
    ///
    /// Postgres: `SELECT ... FROM tracks WHERE work = $1`.
    track: fn(Work) -> Result(Option(Track), Failure),
    /// Record what is known of the tries of a piece of work, replacing
    /// what was. Its own transaction.
    ///
    /// Postgres: `INSERT INTO tracks ... ON CONFLICT (work) DO UPDATE`.
    keep_track: fn(Work, Track) -> Result(Nil, Failure),
    /// A person's skip, in one transaction: pass the work over (move the
    /// reader's place past the line, as `advance` does, or spend the
    /// timer's instance, as a `Spend` change does), write the answer owed, if the
    /// line is an ask, and record its track, which says who skipped it and
    /// why. All are written or none.
    ///
    /// Postgres: `BEGIN; INSERT INTO places ... ON CONFLICT DO UPDATE ...`
    /// (or `UPDATE timers SET status = 'fired' ...`)`; with an answer owed,
    /// the partition's lock as `turn` takes it and `INSERT INTO outbox
    /// ...`; INSERT INTO tracks ... ON CONFLICT (work) DO UPDATE ...;
    /// COMMIT`.
    pass_over: fn(Work, Track, Option(Owed)) -> Result(Nil, Failure),
    /// Every piece of work set aside, parked or skipped, with its track,
    /// in the order they were last recorded.
    ///
    /// Postgres: `SELECT ... FROM tracks WHERE status <> 'open' ORDER BY
    /// recorded_at`.
    set_aside: fn() -> Result(List(#(Work, Track)), Failure),
    /// Every line of `source` that none of the contexts `readers` reads
    /// and that is addressed to a context (`unread_by`), whatever any
    /// place: in the order of the partitions' keys and then of the lines.
    ///
    /// Postgres: `SELECT ... FROM outbox WHERE context = $1 AND kind IN
    /// ('tell', 'ask', 'answer', 'call') AND (addressee IS NULL OR NOT
    /// addressee = ANY($2)) ORDER BY partition, seq`.
    unread: fn(Name, List(Name)) -> Result(List(Stored), Failure),
    /// What each partition of `context` that a committed turn wrote (or
    /// only the partition given) holds outside its storage: its lines, in
    /// order, and its timer rows, in the order of their commands; in the
    /// order of the partitions' keys. A read of what is committed, all of
    /// one moment, that takes no lock and writes nothing: for the
    /// reconciliation, which checks every line and timer, and for a screen
    /// that shows until when a partition waits.
    ///
    /// Postgres: in one `REPEATABLE READ, READ ONLY` transaction, `SELECT
    /// partition FROM partitions [WHERE partition = $2]`, then the
    /// partitions' lines from `outbox` and their rows from `timers`.
    contents: fn(Name, Option(Partition)) -> Result(List(Contents), Failure),
  )
}

/// Whether a context's tables are in place.
pub type Installation {
  Installed
  /// The tables are at version `found` (`None`: not there at all), and
  /// this backend expects `expected`.
  NotInstalled(expected: Int, found: Option(Int))
}

/// What one partition of a context holds outside its storage.
pub type Contents {
  Contents(partition: Partition, lines: List(Stored), timers: List(Timer))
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
  /// with what storage wrote, and commit. Each line and each arming names
  /// the root of the record (`root_of`).
  Commit(record: Record, lines: List(Line), timers: List(TimerChange))
  /// Write nothing.
  Rollback
}

/// The answer a reader owes an ask it passes over: `line`, written in the
/// outbox of the reader's `partition` the ask addressed, under that
/// partition's lock, naming the ask's `root`.
pub type Owed {
  Owed(partition: Partition, line: Line, root: Root)
}

/// What a partition recorded for one command id: the digest of the
/// command's encoding, its outcome, and where it came from.
pub type Record {
  Record(id: Id, digest: String, outcome: Outcome, source: Source)
}

/// Where a recorded command came from.
pub type Source {
  /// Sent directly, with its origin as the plan's codec wrote it: it is
  /// its own root.
  Direct(origin: String)
  /// Came of the direct command at `root`: a delivery, a firing or a
  /// result.
  Derived(root: Root)
}

/// The root of what a turn of `partition` of `context` commits under
/// `record`: the record itself, when it is of a direct command, or the
/// root it names. Every line and every arming the turn writes names it.
pub fn root_of(context: Name, partition: Partition, record: Record) -> Root {
  case record.source {
    Direct(_) -> Root(of: context, partition:, id: record.id)
    Derived(root) -> root
  }
}

/// A recorded outcome.
pub type Outcome {
  /// Applied, with its answer as its codec wrote it.
  WasApplied(answer: String)
  /// Refused, with the refusal as its codec wrote it.
  WasRefused(refusal: String)
}

/// One line of a partition's outbox: a message a committed turn owes, and
/// the id of the command whose turn wrote it.
pub type Line {
  Line(cause: Id, message: Message)
}

/// A line as committed, with its identity and the direct command at its
/// root.
pub type Stored {
  Stored(id: LineId, cause: Id, root: Root, message: Message)
}

/// A line offered to a reader, and what is recorded of its delivery to
/// that reader.
pub type Head {
  Head(line: Stored, track: Option(Track))
}

/// What one context reads of one source context: the facts of the kinds
/// it hears, each at its version, and the lines addressed to it.
pub type Reading {
  Reading(reader: Name, source: Name, kinds: List(#(String, Int)))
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
  /// The answer to the ask written as the line `ask`, for the partition
  /// that asked: the answer (`Ok`) or the refusal (`Error`), as the asked
  /// inbox's codecs wrote them.
  Answer(ask: LineId, came: Reply(String, String))
  /// A call of the outside system `outside`.
  Call(outside: String, body: String)
}

/// Whether a reading reads a message of its source: a fact of a kind it
/// hears, a line addressed to its reader (a tell, an ask, or the answer to
/// one of its asks), or, from the reader's own partitions, a call it made.
pub fn reads(reading: Reading, message: Message) -> Bool {
  case addressee(message), message {
    Ok(to), _ -> to == reading.reader
    Error(Nil), Fact(kind:, version:, ..) ->
      kinds_contain(reading.kinds, kind, version)
    Error(Nil), Call(..) -> reading.source == reading.reader
    Error(Nil), _ -> False
  }
}

/// The work of a line its reader reads: performing it, if it is a call;
/// delivering it otherwise.
pub fn work_of(reader: Name, line: Stored) -> Work {
  case line.message {
    Call(..) -> work.Perform(line.id)
    _ -> work.Deliver(reader, line.id)
  }
}

/// The context a line is addressed to, if it is addressed: a tell's or an
/// ask's receiver, an answer's asker.
pub fn addressee(message: Message) -> Result(Name, Nil) {
  case message {
    Tell(to:, ..) | Ask(to:, ..) -> Ok(to)
    Answer(ask:, ..) -> Ok(ask.of)
    Fact(..) | Call(..) -> Error(Nil)
  }
}

/// Whether a message is one that none of the contexts `readers` can ever
/// read: a line addressed to a context not among them.
pub fn unread_by(readers: List(Name), message: Message) -> Bool {
  case addressee(message) {
    Ok(to) -> !list.contains(readers, to)
    Error(Nil) -> False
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
  /// Spend the instance `generation` of the timer of `command`: mark it
  /// fired, if it is still the armed one; otherwise do nothing. A firing's
  /// turn spends its instance first, so that the instance is fired exactly
  /// when its command's turn committed.
  Spend(command: String, generation: Int)
}

/// A timer row of a partition: the command it fires, when, its last
/// instance (the number of times it was armed), whether it will fire, and
/// the direct command at the root of the turn that armed that instance.
pub type Timer {
  Timer(
    command: String,
    due: Timestamp,
    generation: Int,
    status: TimerStatus,
    root: Root,
  )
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
  /// The store did not answer. Of a turn: before anything was committed,
  /// so nothing was written. Of any other operation that writes, whose
  /// one statement commits on its own: it may have been written, its
  /// answer lost. Each such write is idempotent (a place moves only
  /// forward, a timer's instance is spent once, a track is replaced), so
  /// doing it again is safe.
  StoreDown(reason: String)
  /// The commit was sent and its answer lost: it may have been written.
  OutcomeUnknown(why: canton.Unknown)
  /// The turn's work crashed: the transaction was rolled back.
  TurnCrashed(reason: String)
}
