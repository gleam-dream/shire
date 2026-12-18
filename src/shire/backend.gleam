//// The backend port: the one interface the library's turn and its system
//// are written against. It is internal to backends: an author picks a
//// backend (`shire/memory.backend`) and never calls these fields.
////
//// What a backend promises:
////
//// - `turn` runs one turn of one partition of one state machine under that
////   partition's lock: a second turn of the same partition, from any
////   caller, waits until this one ends. A turn touches only its own
////   partition.
//// - Everything a turn writes commits atomically or not at all: what the
////   state machine's storage wrote through the session's native handle, the
////   record of the command, the outbox lines, and the timer changes.
//// - Every other operation is its own short transaction, or a read of
////   what is committed. None of them takes a partition's lock. A write
////   whose answer was lost may have been done (`StoreDown`); each is
////   idempotent, so doing it again is safe.
//// - Time comes only from `now`, the clock the backend was given.
////
//// ## Transactions of one delivery
////
//// Delivering a line is one transaction in the reader's store: the
//// receiver's turn, in the RECEIVER's partition (the reader is the
//// receiver), under an id derived from the line and its reader, checks
//// that the line is still the reader's head, and commits the receiver's
//// state, its record of that id, its own lines and timers, and the
//// reader's place moved past the line. When the turn does not settle the
//// line (tried again later, or parked), `keep_track` records it in a
//// transaction of its own. A crash in between leaves the place where it
//// was, so the line is delivered again: the receiver finds the id
//// recorded and answers as the first time, without running anything.
//// Firing a timer spends the timer's instance in the firing's own commit
//// (`Spend`), so a timer whose firing committed is never offered again,
//// and is not armed.
////
//// ## Finding work
////
//// A reader's progress in a source is kept in the reader's own tables, in
//// two parts. A scan mark says how far the reader has looked at the
//// source's lines in the order they were committed; each line it reads
//// that the scan passes is noted on the reader's place in the line's
//// partition (`upto`, the last line noted). A place is behind while its
//// `next` line is at or before `upto`. Finding work reads only the lines
//// committed past the mark and the places that are behind, so a reader
//// that is caught up costs one probe of each, whatever the store holds,
//// and a reader far behind costs what it takes.
////
//// The mark is a hint. What is done is decided by each line's place and
//// by the id its delivery runs under, never by the mark: a mark behind
//// where it could be only has lines walked and noted again, which changes
//// nothing (`upto` only grows, and a line before `next` is never behind).
//// So the mark moves only forward, and a copy that finds it held by
//// another copy skips writing it rather than wait.
////
//// ## Copies
////
//// Copies of a system on one backend divide the work by claims: `claim`
//// gives each copy only work no other copy holds a live claim on, and
//// claims it until a time by the backend's clock. A
//// copy that dies holds its claims until they lapse; then any copy takes
//// the work. A copy that stops lets go of them (`release`). A claim only divides the work: each piece still applies
//// once, by the id its turn runs under, and its bookkeeping only moves
//// forward (a place never moves back, a timer's instance is spent once),
//// so two copies that do the same piece (a claim lapsed under a slow
//// copy) cost work done twice, never a wrong result.
////
//// An outside call is the one piece of work that is not done twice. Each
//// call is a row of its own, written in the commit that writes its line
//// (a `CallRow`: its line and its `CallState`), not a line read through a
//// place: so a call begun holds
//// back no other work. `begin_call` marks it begun until the outside's
//// patience lapses, in one statement, before it is performed. A call
//// begun is offered to no copy until its patience lapses, and then, as
//// its schedule says, only to have its result stored as uncertain. The
//// row is deleted in the commit that stores the call's result (`Storing`),
//// or in a person's skip: a call with no row and a line is a call done, and
//// the record of its result, or the track of its skip, says so.
////
//// ## What is deleted
////
//// History is kept: records, lines, timer rows and the tracks of work a
//// person skipped. A row only open work needs is deleted when the work
//// closes, in the commit that closes it: an answer owed, by the turn that
//// settles it; a call's row, by the commit that stores its result or a
//// person's skip; the track of work tried again, by the commit that passes
//// the work (its delivery, its firing, its result stored, or `advance`);
//// and the track of a firing tried again or parked, by the commit that
//// disarms its timer or arms it anew, as its instance can never fire
//// then. Nothing reads such a row after its work closed: a parked track
//// of work that can never run again would be listed for a person who can
//// do nothing with it.
////
//// ## A backend of its own package
////
//// A backend is built on this module and the public API alone: it fills
//// a `Backend`; its storages reach its own handle on a turn with
//// `native_of`; it keeps ids by their keys (`contract.id_key`) and reads
//// them back with `id_from_key`.

import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/string
import gleam/time/timestamp.{type Timestamp}
import shire
import shire/contract.{type Id, type Name, type Partition, type Reply}
import shire/storage
import shire/work.{
  type Chain, type LineId, type TimerId, type Track, type Work, Chain, Root,
}

/// A backend, as the library uses it.
pub type Backend {
  Backend(
    /// The backend's own handle, read only by the backend's own module.
    native: Dynamic,
    /// Which kind of backend this is (`memory.kind`, or another backend's own): a storage
    /// runs on one kind of backend only (`storage.Storage.runs_on`).
    kind: String,
    /// The backend's clock.
    now: fn() -> Timestamp,
    /// The document of the partition whose turn or query holds the
    /// handle `native` (`Session.native`, or the handle a `query` gives):
    /// what `storage.document` keeps, as text, in the turn's own
    /// transaction. A query's document cannot be written.
    document: fn(Dynamic) -> storage.Document,
    /// Whether the tables of `state_machine` are installed as this backend
    /// expects them: checked once, when a system starts.
    installation: fn(Name) -> Result(Installation, Failure),
    /// Take the partition's lock, open its transaction and run `work` with
    /// the turn's session. Then end it as `work` says: `Commit` writes the
    /// ending's record, lines and timers with what storage wrote, in one
    /// transaction; `Seen` writes only the entry's place; `Rollback` writes
    /// nothing at all. The value `work` returns beside its ending passes
    /// through untouched: it is how the turn above the port carries its
    /// typed result out.
    ///
    /// The entry's guard is checked first, in the statement that takes the
    /// lock: a delivery runs only while its line is its reader's head and
    /// offered, a firing only while its instance is the armed one, due and
    /// offered; otherwise the turn is `NotOffered` and writes nothing.
    /// Then, under the lock and before `work` runs, the session's `record`
    /// and `timers` are read, in one statement on a database: a turn reads
    /// them once whatever it does, and a read that fails is `Unanswered`.
    /// The backend gives the rows as stored and reads no timer's value: a
    /// row whose value no longer reads is the turn's to judge. A
    /// delivery's place moves past its line in the turn's own commit
    /// (`Commit` or `Seen`): the reader is the state machine whose turn it is,
    /// so its place is in the same store.
    ///
    /// The lines a commit writes are numbered in the order given, after
    /// the partition's last line, from 1: the partition's lock makes the
    /// last line read inside the turn the last there is.
    turn: fn(Name, Partition, Entry, fn(Session) -> #(Ending, Dynamic)) ->
      Result(Dynamic, TurnFailure),
    /// Run `read` with the native handle for a query of a partition, and
    /// read beside it how the partition stands: its count of turns and its
    /// armed timer rows, all of one moment with what `read` reads. It
    /// reads what is committed, takes no lock, and cannot write. What
    /// `read` returns passes through untouched. A failure is the store's:
    /// it gave no handle to read with.
    query: fn(Name, Partition, fn(Dynamic) -> Dynamic) ->
      Result(#(Dynamic, Standing), Failure),
    /// What a partition of a state machine recorded under an id, as committed,
    /// outside any turn: for the reconciliation and for roots.
    recorded: fn(Name, Partition, Id) -> Result(Option(Record), Failure),
    /// What a reader's store holds of the work waiting for it, for one
    /// copy, at the claim's `now`: the reader's scan mark in each of
    /// `sources`; of each source, at most `at_most` of the places that are
    /// behind and offered (not parked, not waiting to be tried again, not
    /// claimed by another copy), those behind the longest first; and at
    /// most `at_most` of the reader's own armed timers due and offered, the
    /// earliest due first; and at most `at_most` of the reader's own calls
    /// not done and offered, the earliest written first. Reads only.
    survey: fn(Name, List(Name), Int, Claim) -> Result(Survey, Failure),
    /// The lines of `source` committed past each reading's mark, in commit
    /// order, at most `limit` walked per reading: of them, those the reader
    /// reads, and the mark past the last line walked. Reads only. A line is
    /// walked only once the transaction that wrote it and every transaction
    /// older than it has ended, so no line is ever committed behind a mark.
    walk: fn(Name, List(#(Reading, Mark)), Int) -> Result(List(Walked), Failure),
    /// The mark past every line of `source` that a walk could read now, and
    /// before every line it could not: where an edge that starts now
    /// starts. Reads only.
    frontier: fn(Name) -> Result(Mark, Failure),
    /// Keep, in the reader's store, the start of each of its edges given,
    /// `(source, kind, start)`, unless a start of that edge is kept
    /// already; then give the start kept of each. Its own transaction;
    /// doing it again changes nothing.
    starts: fn(Name, List(#(Name, String, Mark))) ->
      Result(List(#(Name, String, Mark)), Failure),
    /// Note on the reader's places the lines walked of each source that it
    /// reads, and move its mark in that source forward to the walk's, in
    /// one transaction; then give each place noted that is now behind and
    /// offered at the claim's `now`, as `survey` does. A mark another copy
    /// is writing is left as it is, never waited for: it is a hint.
    note: fn(Name, List(Walked), Claim) -> Result(List(Candidate), Failure),
    /// The head of each place given: the first line at or after its `next`
    /// that its reader reads. Reads only, in the source's store.
    heads: fn(Name, List(#(Reading, Candidate))) ->
      Result(List(#(Name, LineId)), Failure),
    /// Claim, for the claim's holder until `claim.until`, each piece of
    /// the reader's work given: a delivery of the head `heads` read, if its
    /// place is behind, not past the head, and offered, recording the head
    /// on it (a place moves only past a line its reader reads, so a head
    /// not passed is still its place's head); a firing, if its instance is
    /// still armed and offered; a call, if it still has its row and is
    /// offered. The work claimed, in the order given. One statement in the
    /// reader's store. A live claim of the holder's own keeps its lease: a
    /// claim is never extended.
    claim: fn(Name, List(Work), Claim) -> Result(List(Work), Failure),
    /// Move the place of `reader` in the line's source partition past the
    /// line, if the line is the head recorded there: whether it moved. Its
    /// own transaction: for a line delivered with no turn (a fact the
    /// reader ignores) or whose turn found its outcome recorded elsewhere.
    /// A place that moves deletes the open track of the line's delivery.
    advance: fn(Name, LineId) -> Result(Bool, Failure),
    /// Whether the line is the head recorded at its reader's place, and
    /// offered at `now`: not parked, not waiting to be tried again. Of a
    /// call, whether it has its row and is so offered.
    offered: fn(Name, LineId, Timestamp) -> Result(Bool, Failure),
    /// Begin the outside call written as the line, at the claim's `now`, for
    /// its holder: the durable mark, written before the call is performed,
    /// that makes a call performed at most once. Only while the call is
    /// offered to the holder (`call_offered`). A call pending is begun
    /// until `claim.until`, the end of the outside's patience, free of any
    /// claim, and no copy is offered it before then, its holder included
    /// (`Began`). A call begun whose patience lapsed is not begun again: it
    /// is `Lapsed`, and its result is uncertain. Otherwise `NotBegun`. One
    /// statement in the reader's store, which waits on no lock but its
    /// row's: two copies never both begin one call. A write whose answer
    /// was lost may have begun the call (`StoreDown`).
    begin_call: fn(Name, LineId, Claim) -> Result(Beginning, Failure),
    /// Let go of every claim the holder given holds in the reader's store,
    /// on its places, its timers and its calls, so that any copy is offered
    /// the work at once: for a copy that stops. A call begun stays begun:
    /// it is held for its outside's patience, which no claim is. Its own
    /// transaction; doing it again is safe.
    release: fn(Name, String) -> Result(Nil, Failure),
    /// Each place of `reader` in the partitions of `source` that it has
    /// moved, with its `next` line: for the reconciliation.
    places: fn(Name, Name) -> Result(List(#(Partition, Int)), Failure),
    /// The line `id`, as committed, if there is one: how a reader finds
    /// the ask an answer answers.
    line: fn(LineId) -> Result(Option(Stored), Failure),
    /// The earliest time after which one of the state machines given has work
    /// that waits on the clock: an armed timer coming due, or an instant of
    /// `wakes` (of a call, `call_wakes`). A read of indexes.
    next_wake: fn(List(Name), Claim) -> Result(Option(Timestamp), Failure),
    /// What the reader's store says of its backlog, for watching: never a
    /// scan of the store, only of what is behind, waiting or parked, and
    /// the size of each of its tables.
    watched: fn(Name) -> Result(Watched, Failure),
    /// The time of the turn of the first line past each mark, if there is
    /// one: one index probe per mark.
    first_after: fn(Name, List(Mark)) ->
      Result(List(Option(Timestamp)), Failure),
    /// What is recorded of the tries of a piece of work, if anything: of
    /// work that has passed, only a person's skip, as an open track is
    /// deleted when its work passes.
    track: fn(Work) -> Result(Option(Track), Failure),
    /// Record what is known of the tries of a piece of work, replacing
    /// what was, and schedule it so: while open, it is offered again from
    /// its `retry_at`; parked, not until a person retries it. Its claim is
    /// let go. Its own transaction. Only while the work still waits at
    /// its place (its line the place's head, its timer instance armed, or
    /// its call's row there): work passed over, delivered, fired or stored
    /// meanwhile gets no track.
    keep_track: fn(Work, Track) -> Result(Nil, Failure),
    /// A person's retry, in one transaction, only while the work still
    /// waits at its place and its track is parked: replace its track with
    /// `track`, and schedule it so, as `keep_track` does. Whether it did:
    /// work that no longer waits (passed over, delivered, fired, stored,
    /// its timer's instance disarmed or replaced) or is not parked (another
    /// person retried or skipped it) is left as it is.
    unpark: fn(Work, Track) -> Result(Bool, Failure),
    /// A person's skip, in one transaction, only while the work still
    /// waits at its place and its track is parked: pass the work over (move
    /// the reader's place past the line, as `advance` does, spend the
    /// timer's instance, as a `Spend` change does, or delete the call's
    /// row), write the answer owed, if the line is an ask or a call, and
    /// record its track, which says who skipped it and why. All are written
    /// or none. Whether it did: work that no longer waits or is not parked
    /// is left as it is, and no answer is written. With an answer owed, the
    /// partition that owes it is locked first, as a turn of it locks it,
    /// so a skip and a turn of that partition never both write.
    pass_over: fn(Work, Track, Option(Owed)) -> Result(Bool, Failure),
    /// Every piece of work set aside, parked or skipped, with its track,
    /// in the order they were last recorded.
    set_aside: fn() -> Result(List(#(Work, Track)), Failure),
    /// Every line of `source` that is addressed to a state machine none of the
    /// state machines `readers` is (`unread_by`), whatever any place: in the
    /// order of the partitions' keys and then of the lines.
    unread: fn(Name, List(Name)) -> Result(List(Stored), Failure),
    /// What each partition of `state_machine` that a committed turn wrote (or
    /// only the partition given) holds outside its storage: its lines, in
    /// order, and its timer rows, in the order of their keys; in the
    /// order of the partitions' keys. A read of what is committed, all of
    /// one moment, that takes no lock and writes nothing: for the
    /// reconciliation, which checks every line and timer, and for a screen
    /// that shows until when a partition waits.
    contents: fn(Name, Option(Partition)) -> Result(List(Contents), Failure),
    /// Every answer `state_machine` owes, with the partition that owes it, in
    /// the order of the partitions' keys and then in the order owed. A
    /// read of what is committed, of the rows still owed only.
    owed: fn(Name) -> Result(List(#(Partition, Owing)), Failure),
  )
}

/// The backend's own handle on the turn a storage loads and saves in: the
/// `Session.native` of the turn, or the handle a `query` gave. A backend's
/// own storages read it to reach the backend's transaction; a storage
/// written for one kind of backend reads only that backend's handle.
pub fn native_of(turn: storage.Turn) -> Dynamic {
  storage.native(turn)
}

/// The turn of `partition` on `backend` that holds the backend's handle
/// `native`, as the library opens one around every load and save.
pub fn storage_turn(
  on backend: Backend,
  partition partition: Partition,
  native native: Dynamic,
) -> storage.Turn {
  storage.open(partition:, native:, document: backend.document(native))
}

/// The id whose key is `key` (`contract.id_key`): how a backend that keeps
/// ids by their keys reads one back.
pub fn id_from_key(key: String) -> Result(Id, Nil) {
  contract.id_from_key(key)
}

/// An answer a partition owes for the command recorded under `id`, as its
/// codec wrote it (`command`), since the time of the turn that owed it.
/// Kept until a turn of the partition settles it, and deleted then: the
/// record holds the answer settled.
pub type Owing {
  /// Owed to the command's direct caller, who reads it from its record.
  OwedToCaller(id: Id, command: String, since: Timestamp)
  /// Owed to the ask written as the line `ask`, which stands in `chain`:
  /// `id` is the ask's delivery.
  OwedToAsk(
    id: Id,
    command: String,
    since: Timestamp,
    ask: LineId,
    chain: Chain,
  )
}

/// An answer owed before, settled in a turn: `answer`, as the inbox's codec
/// wrote it, becomes the record's answer, and the answer is no longer owed.
pub type Settled {
  Settled(owing: Owing, answer: String)
}

/// The answer line a settled answer writes, to an ask, and its chain: the
/// line the ask's own turn would have written, one deeper than the ask. A
/// direct caller's answer is its record, and writes no line.
pub fn settled_line(settled: Settled) -> Option(#(Line, Chain)) {
  case settled.owing {
    OwedToAsk(id:, ask:, chain:, ..) ->
      Some(#(
        answer_line(id, ask, contract.Answered(settled.answer)),
        work.next(chain),
      ))
    OwedToCaller(..) -> None
  }
}

/// The line that answers the ask or the call written as `ask` with what
/// `came`, written by the turn of `cause`.
pub fn answer_line(
  cause: Id,
  ask: LineId,
  came: Reply(String, String),
) -> Line {
  Line(cause:, message: Answer(ask:, came:))
}

/// How a partition stands beside its state (`query`): how many turns
/// committed in it, its armed timer rows in the order of their keys, and
/// the answers it owes, in the order owed.
pub type Standing {
  Standing(turns: Int, armed: List(Timer), owed: List(Owing))
}

/// The row of one outside call of a partition, while it has no result
/// stored: the line that wrote it, and where the call stands. The commit
/// that stores its result, or a person's skip, deletes it.
pub type CallRow {
  CallRow(seq: Int, state: CallState)
}

/// Where an outside call stands.
pub type CallState {
  /// Not begun: offered as `schedule` says.
  Pending(schedule: Schedule)
  /// Begun, and held for its outside's patience, `until`: offered to no
  /// copy before, then as `schedule` says, only to store its result as
  /// uncertain.
  Begun(until: Timestamp, schedule: Schedule)
}

/// How a piece of work (a reader's place behind, a timer's armed instance,
/// a call not begun) is offered to the copies of a system.
pub type Schedule {
  /// Offered to every copy.
  Free
  /// Tried before, and offered to no copy before `until`.
  Paused(until: Timestamp)
  /// Set aside for a person: offered to no copy until a person retries it.
  Parked
  /// Claimed by the copy `holder` until `lease` (see `Claim`).
  Held(holder: String, lease: Timestamp)
}

/// Whether work so scheduled waits on nothing at `now` but, perhaps, a
/// claim: not parked, and its pause over.
pub fn ready(schedule: Schedule, now: Timestamp) -> Bool {
  case schedule {
    Free | Held(..) -> True
    Paused(until) -> reached(until, now)
    Parked -> False
  }
}

/// Whether work so scheduled is offered to the claim's copy at its time:
/// ready, and claimed by no other copy whose lease runs. A claim is its
/// holder's until its lease, which it never extends; once lapsed, the work
/// is offered to every other copy at once, and to the holder that let it
/// lapse only one lease later.
pub fn offered(schedule: Schedule, claim: Claim) -> Bool {
  case schedule {
    Held(holder:, lease:) if holder == claim.holder ->
      !reached(lease, claim.now)
      || reached(after_lapse(lease, claim), claim.now)
    Held(lease:, ..) -> reached(lease, claim.now)
    _ -> ready(schedule, claim.now)
  }
}

/// Work so scheduled claimed for the claim's copy: a live claim of its own
/// keeps its lease; any other schedule is held until the claim's `until`.
pub fn claimed(schedule: Schedule, claim: Claim) -> Schedule {
  case schedule {
    Held(holder:, lease:) if holder == claim.holder ->
      case reached(lease, claim.now) {
        False -> schedule
        True -> Held(claim.holder, claim.until)
      }
    _ -> Held(claim.holder, claim.until)
  }
}

/// The instants after the claim's `now` at which work so scheduled, not
/// offered to the claim's copy, may be offered to it by the clock alone:
/// its pause ending, another copy's lease lapsing, or its own lapsed lease
/// one lease later.
pub fn wakes(schedule: Schedule, claim: Claim) -> List(Timestamp) {
  case schedule {
    Paused(until) -> [until]
    Held(holder:, lease:) if holder == claim.holder ->
      case reached(lease, claim.now) {
        True -> [after_lapse(lease, claim)]
        False -> []
      }
    Held(lease:, ..) -> [lease]
    Free | Parked -> []
  }
  |> list.filter(fn(at) { !reached(at, claim.now) })
}

/// Whether a call so standing is offered to the claim's copy: as its
/// schedule says, and, once begun, not before its patience lapses.
pub fn call_offered(state: CallState, claim: Claim) -> Bool {
  case state {
    Pending(schedule) -> offered(schedule, claim)
    Begun(until:, schedule:) ->
      reached(until, claim.now) && offered(schedule, claim)
  }
}

/// `wakes`, of a call so standing: its patience lapsing, too.
pub fn call_wakes(state: CallState, claim: Claim) -> List(Timestamp) {
  case state {
    Pending(schedule) -> wakes(schedule, claim)
    Begun(until:, schedule:) ->
      [until, ..wakes(schedule, claim)]
      |> list.filter(fn(at) { !reached(at, claim.now) })
  }
}

/// A call so standing, its schedule changed by `change`.
pub fn rescheduled(
  state: CallState,
  change: fn(Schedule) -> Schedule,
) -> CallState {
  case state {
    Pending(schedule) -> Pending(change(schedule))
    Begun(until:, schedule:) -> Begun(until:, schedule: change(schedule))
  }
}

/// How work is scheduled after a try that did not settle it, as `track`
/// records: offered again from its `retry_at`, or parked.
pub fn scheduled(track: Track) -> Schedule {
  case track.status, track.retry_at {
    work.Open, Some(at) -> Paused(at)
    work.Open, None -> Free
    _, _ -> Parked
  }
}

/// Whether `now` is at or past `at`.
fn reached(at: Timestamp, now: Timestamp) -> Bool {
  timestamp.compare(at, now) != order.Gt
}

/// When a lapsed lease is offered again to the holder that let it lapse:
/// one lease, of the claim's length, after it lapsed.
fn after_lapse(lease: Timestamp, claim: Claim) -> Timestamp {
  timestamp.add(lease, timestamp.difference(claim.now, claim.until))
}

/// What beginning an outside call found (`begin_call`).
pub type Beginning {
  /// This copy began the call, and is to perform it.
  Began
  /// The call was begun before and its patience lapsed: it is not
  /// performed, and its result is uncertain.
  Lapsed
  /// The call is not offered to this copy: done (no row), parked, waiting, claimed
  /// by another copy, or begun and its patience still running.
  NotBegun
}

/// Whether a state machine's tables are in place.
pub type Installation {
  Installed
  /// The tables are at version `found` (`None`: not there at all), and
  /// this backend expects `expected`.
  NotInstalled(expected: Int, found: Option(Int))
}

/// What one partition of a state machine holds outside its storage.
pub type Contents {
  Contents(
    partition: Partition,
    lines: List(Stored),
    timers: List(Timer),
    /// Its call rows, of the calls with no result stored, in the order of
    /// their lines.
    calls: List(CallRow),
  )
}

/// One open turn, under its partition's lock.
pub type Session {
  Session(
    /// The backend's handle on this turn (on a database, its transaction),
    /// for the state machine's storage.
    native: Dynamic,
    /// What this partition recorded before under the turn's id.
    record: Option(Record),
    /// This partition's timer rows, armed, disarmed or fired, in the
    /// order of their keys.
    timers: List(Timer),
    /// The answers this partition owes, in the order owed, read in the
    /// turn.
    owed: fn() -> Result(List(Owing), Failure),
  )
}

/// How a turn ends.
pub type Ending {
  /// Write the record, the lines in order and the timer changes in order,
  /// with what storage wrote, count the turn, and commit. Each line stands
  /// in `lines_chain` of the record, each arming in its `arming_chain`. The entry's place, if it
  /// delivers a line, moves past it; the entry's call, if it stores one,
  /// has its row deleted; and the open track of the work the entry passes
  /// (a delivery, a firing, a call's result stored), if it has one, is
  /// deleted. Each line that is a call writes its call's row. `owes`: the
  /// answer the record's command is owed, kept until settled. `settled`:
  /// answers owed before, each its record's answer now and owed no more,
  /// its row deleted, with its answer line (`settled_line`) written after
  /// `lines`; a record no longer owed is left as it is.
  Commit(
    record: Record,
    lines: List(Line),
    timers: List(TimerChange),
    owes: Option(Owing),
    settled: List(Settled),
  )
  /// The command was recorded before, and its outcome settles what the
  /// entry delivers: write nothing but the entry's place, which moves past
  /// its line, if it delivers one, deleting its open track.
  Seen
  /// Write nothing.
  Rollback
}

/// What a turn is entered for: the id it runs under, and what must hold
/// for it to run at all.
pub type Entry {
  Entry(id: Id, guard: Guard)
}

/// What must hold, read in the statement that takes the partition's lock,
/// for a turn to run.
pub type Guard {
  /// Nothing: a command sent directly.
  Unguarded
  /// The line is its reader's head, recorded at its place by `claim`, and
  /// is offered at `now`: not parked, not waiting to be tried again. The
  /// reader is the state machine whose turn it is. The turn's commit moves the
  /// reader's place past the line.
  Delivering(line: LineId, now: Timestamp)
  /// As `Delivering`, for a turn of one of the values a fact is heard as,
  /// before the last: its commit leaves the reader's place where it is,
  /// and the turn of the last one moves it.
  Hearing(line: LineId, now: Timestamp)
  /// The instance is its timer's armed one, due at `now`, and offered.
  Firing(timer: TimerId, now: Timestamp)
  /// The call has its row: no result of it is stored, and no person passed
  /// it over. The turn's commit stores its result and deletes the row.
  Storing(call: LineId)
}

/// How far a reader has walked the lines of one source, in the order they
/// were committed: past the line `(tx, partition, seq)`, where `tx` orders
/// commits (on a database, say, the writing transaction's id; in memory a
/// count of commits). The mark of a reader that has walked nothing is `start`.
pub type Mark {
  Mark(tx: Int, partition: String, seq: Int)
}

/// The mark before every line.
pub const start = Mark(tx: 0, partition: "", seq: 0)

/// What a reader's store says of its backlog (`watched`).
pub type Watched {
  Watched(
    /// Per source: the lines noted behind on its places, parked or not,
    /// and since when the longest behind has been; in the reader itself,
    /// its calls not done count as behind, since they were written.
    behind: List(#(Name, Int, Option(Timestamp))),
    /// Its marks, per source.
    marks: List(#(Name, Mark)),
    /// Its places and timers tried again after a pause.
    retrying: Int,
    /// Its places and timers parked for a person.
    parked: Int,
    /// How many rows the state machine holds in each of the library's
    /// tables, by table: `partitions`, `records`, `outbox`, `timers`,
    /// `places`, `calls`, `owed`, `marks`, `edges`, `tracks` and
    /// `documents` (the states `storage.document` keeps). Exact where
    /// counting is cheap; a backend that would have to scan a table to count
    /// gives its statistics' estimate instead, and says so in its package.
    sizes: List(#(String, Int)),
    /// The lines the state machine wrote, committed, that no walk reads
    /// yet because the backend holds them back (on a database, say, until
    /// every transaction begun before them has ended), and the time of the
    /// turn of the oldest; none on a backend whose walks read every
    /// committed line. A backend that would scan to count them may stop
    /// counting at a bound its package names.
    held_back: Option(#(Int, Timestamp)),
  )
}

/// What a reader's store holds of the work waiting for it (`survey`).
pub type Survey {
  Survey(
    /// The reader's mark in each source it has walked.
    marks: List(#(Name, Mark)),
    /// Its places behind, then its own timers due, the earliest due
    /// first, then its own calls not done, the earliest written first:
    /// each offered.
    offers: List(Offer),
  )
}

/// Something offered to a reader (`survey`).
pub type Offer {
  /// A place behind: its head is read from its source before it is
  /// claimed as a delivery.
  Behind(place: Candidate)
  /// A timer instance due, or a call not done, and since when: the
  /// instant it was due, or the time it was written.
  Ready(work: Work, since: Timestamp)
}

/// Since when an offer has waited.
pub fn offered_since(offer: Offer) -> Timestamp {
  case offer {
    Behind(place) -> place.since
    Ready(since:, ..) -> since
  }
}

/// A reader's place in one partition of a source that is behind and
/// offered: its next line, the last line noted that it reads, and since
/// when it has been behind, by the store's clock.
pub type Candidate {
  Candidate(
    source: Name,
    partition: Partition,
    next: Int,
    upto: Int,
    since: Timestamp,
  )
}

/// What one walk found for one reading: the lines it reads, its mark
/// after the walk, and whether the walk stopped at its limit, so that more
/// lines may be past the mark.
pub type Walked {
  Walked(reading: Reading, lines: List(Stored), mark: Mark, more: Bool)
}

/// Who takes the work `claim` gives, at what time, and until when no
/// other copy is given it.
///
/// Offered means: not parked, its pause over, and either unclaimed, or
/// claimed by another copy whose lease has lapsed, or claimed by this
/// copy whose lease has not lapsed or lapsed one lease ago (the lease's
/// length is `until - now`). A claim is never extended. So work claimed
/// by a copy that cannot finish it is offered to others after at most one
/// lease, whatever that copy does: lists it again, fails every turn, or
/// dies.
pub type Claim {
  Claim(holder: String, now: Timestamp, until: Timestamp)
}

/// The answer a reader owes an ask or a call it passes over: `line`,
/// written in the outbox of the reader's `partition` the ask addressed (of
/// a call, the partition that called), under that partition's lock, in
/// `chain`, at the time of the skip.
pub type Owed {
  Owed(partition: Partition, line: Line, chain: Chain, at: Timestamp)
}

/// What a partition recorded for one id, and the time of its turn, by the
/// backend's clock, the instant its rules were given.
pub type Record {
  /// A command decided: the command as its codec wrote it, and its
  /// outcome, and where it came from. The same id sent again is the same
  /// command when the one recorded reads, with the codec of the day, as an
  /// equal value.
  Decided(
    id: Id,
    command: String,
    outcome: Outcome,
    source: Source,
    at: Timestamp,
  )
  /// A turn that decided no command, and so answers nothing: a hearing's
  /// or a timer's,
  /// or a call's result stored, which stands in `chain`.
  Noted(id: Id, chain: Chain, at: Timestamp)
}

/// The time of a record's turn.
pub fn recorded_at(record: Record) -> Timestamp {
  case record {
    Decided(at:, ..) | Noted(at:, ..) -> at
  }
}

/// Where a recorded command came from.
pub type Source {
  /// Sent directly, with its origin as the plan's codec wrote it: it is
  /// its own root.
  Direct(origin: String)
  /// Came of what stands in `chain`: a delivery, a firing or a call's
  /// result.
  Derived(chain: Chain)
}

/// The chain of `record` in `partition` of `state_machine`: a direct command
/// begins its own; any other stands in the chain it came of.
pub fn chain_of(
  state_machine: Name,
  partition: Partition,
  record: Record,
) -> Chain {
  case record {
    Decided(source: Direct(_), ..) ->
      Chain(root: Root(of: state_machine, partition:, id: record.id), depth: 0)
    Decided(source: Derived(chain), ..) | Noted(chain:, ..) -> chain
  }
}

/// The chain of what a turn commits under `record`: each line one turn
/// down from the record's chain.
pub fn lines_chain(
  state_machine: Name,
  partition: Partition,
  record: Record,
) -> Chain {
  work.next(chain_of(state_machine, partition, record))
}

/// The chain of an instance armed to fire at `due` by a turn that commits
/// under `record`: one turn down from the record's chain when it is due by
/// the turn's time; one that waits for the clock begins a new chain at
/// the same root.
pub fn arming_chain(
  state_machine: Name,
  partition: Partition,
  record: Record,
  due: Timestamp,
) -> Chain {
  let chain = chain_of(state_machine, partition, record)
  case timestamp.compare(due, recorded_at(record)) {
    order.Gt -> Chain(..chain, depth: 0)
    _ -> work.next(chain)
  }
}

/// The chain of the turn that stores the result of a call that stands in
/// `call`: a result arrives from outside the system, so its turn begins a
/// new chain at the call's root, as a timer that waits for the clock does,
/// however the result came (performed, uncertain once its patience lapsed,
/// or completed later), and the call's answer stands one turn down.
pub fn result_chain(call: Chain) -> Chain {
  Chain(..call, depth: 0)
}

/// A recorded outcome.
pub type Outcome {
  /// Applied, with its answer as its codec wrote it.
  WasApplied(answer: String)
  /// Applied, its answer owed: a later turn that settles it makes it
  /// `WasApplied`. A told command owed is applied and owes nobody: it
  /// stays so.
  WasOwed
  /// Refused, with the refusal as its codec wrote it.
  WasRefused(refusal: String)
}

/// One line of a partition's outbox: a message a committed turn owes, and
/// the id of the command whose turn wrote it.
pub type Line {
  Line(cause: Id, message: Message)
}

/// A line as committed, with its identity, its chain, `tx`, which orders
/// the commits of its state machine (on a database, say, the writing
/// transaction's id; in memory a count of commits), and `at`, the time of the turn that wrote
/// it, by the backend's clock.
pub type Stored {
  Stored(
    id: LineId,
    cause: Id,
    chain: Chain,
    message: Message,
    tx: Int,
    at: Timestamp,
  )
}

/// Where a line stands in the order its state machine's lines were committed.
pub fn mark_of(line: Stored) -> Mark {
  Mark(
    tx: line.tx,
    partition: contract.partition_text(line.id.partition),
    seq: line.id.seq,
  )
}

/// The order of two marks: the order lines were committed in.
pub fn compare_marks(a: Mark, b: Mark) -> order.Order {
  int.compare(a.tx, b.tx)
  |> order.break_tie(string.compare(a.partition, b.partition))
  |> order.break_tie(int.compare(a.seq, b.seq))
}

/// Whether the mark `a` is past the mark `b`.
pub fn past(a: Mark, b: Mark) -> Bool {
  compare_marks(a, b) == order.Gt
}

/// What one state machine reads of one source state machine: the facts of the
/// kinds it hears, each past where its edge starts, and the lines addressed to
/// it.
pub type Reading {
  Reading(reader: Name, source: Name, kinds: List(#(String, Mark)))
}

/// What a line carries and where it goes. Bodies are written with their
/// handle's codec.
pub type Message {
  /// A fact of `of`'s topic `kind`.
  Fact(of: Name, kind: String, body: String)
  /// A command for `partition` of the state machine `to`.
  Tell(to: Name, partition: Partition, body: String)
  /// The same, with an answer owed back to the line's partition.
  Ask(to: Name, partition: Partition, body: String)
  /// The answer to the ask written as the line `ask`, for the partition
  /// that asked, as the asked inbox's codecs wrote it; or the result of
  /// the call written as the line `ask`, stored in the partition that
  /// called: the outside's output answered, its uncertainty refused.
  Answer(ask: LineId, came: Reply(String, String))
  /// A call of the outside system `outside`: an ask whose receiver is the
  /// world, read by the state machine that called.
  Call(outside: String, body: String)
}

/// Whether a reading reads a line of its source: a fact of a kind it
/// hears, past where its edge starts, or a line addressed to its reader (a
/// tell, an ask, or the answer to one of its asks or calls). A call is not
/// read: it is work of its own (`work.Call`).
pub fn reads(reading: Reading, line: Stored) -> Bool {
  case addressee(line.message), line.message {
    Ok(to), _ -> to == reading.reader
    Error(Nil), Fact(kind:, ..) ->
      list.any(reading.kinds, fn(one) {
        one.0 == kind && past(mark_of(line), one.1)
      })
    Error(Nil), _ -> False
  }
}

/// The state machine a line is addressed to, if it is addressed: a tell's or an
/// ask's receiver, an answer's asker.
pub fn addressee(message: Message) -> Result(Name, Nil) {
  case message {
    Tell(to:, ..) | Ask(to:, ..) -> Ok(to)
    Answer(ask:, ..) -> Ok(ask.of)
    Fact(..) | Call(..) -> Error(Nil)
  }
}

/// Whether a message is one that none of the state machines `readers` can ever
/// read: a line addressed to a state machine not among them.
pub fn unread_by(readers: List(Name), message: Message) -> Bool {
  case addressee(message) {
    Ok(to) -> !list.contains(readers, to)
    Error(Nil) -> False
  }
}

/// A change a turn makes to its partition's timers. A timer row is keyed
/// by its timer, as its state machine's codec of timers wrote it when the row
/// was first armed (the field `signal` holds that key). A turn finds the
/// rows of a timer by its value, among its rows (`Session.timers`),
/// and names them here by their keys.
pub type TimerChange {
  /// Arm the timer of the key `signal` to fire at `due`: its next
  /// instance, whether or not it was armed, fired or disarmed before, in
  /// the chain `arming_chain` gives it. The track of the instance it
  /// replaces goes, unless a person skipped it.
  Arm(signal: String, due: Timestamp)
  /// Disarm the timer of the key `signal`, and delete the track of its
  /// instance, unless a person skipped it. Disarming a key that has no
  /// row does nothing.
  Disarm(signal: String)
  /// Spend the instance `generation` of the timer of `signal`: mark it
  /// fired, if it is still the armed one; otherwise do nothing. A firing's
  /// turn spends its instance first, so that the instance is fired exactly
  /// when its firing's turn committed.
  Spend(signal: String, generation: Int)
}

/// A timer row of a partition: its timer, as written when the row was
/// first armed, which is the row's key (`signal`); when; its last instance
/// (the number of times it was armed); whether it will fire; and the
/// chain its firing's turn runs in.
pub type Timer {
  Timer(
    signal: String,
    due: Timestamp,
    generation: Int,
    status: TimerStatus,
    chain: Chain,
  )
}

/// Whether a timer will fire.
pub type TimerStatus {
  Armed
  Disarmed
  /// Spent: its firing was applied, or a person skipped it. It does not
  /// fire again.
  Fired
}

/// Why an operation other than a turn has no result: the store did not
/// answer. Of an operation that writes, whose one statement commits on
/// its own, it may have been written, its answer lost. Each such write is
/// idempotent (a place moves only forward, a timer's instance is spent
/// once, a track is replaced), so doing it again is safe.
pub type Failure {
  StoreDown(reason: String)
}

/// Why a turn has no result.
pub type TurnFailure {
  /// The partition's lock was not taken in time: nothing was written.
  LockNotTaken
  /// The store did not answer before anything was committed: nothing was
  /// written.
  Unanswered(reason: String)
  /// The commit was sent and its answer lost: it may have been written.
  OutcomeUnknown(why: shire.Unknown)
  /// The turn's work crashed: the transaction was rolled back.
  TurnCrashed(reason: String)
  /// The turn's guard did not hold: what it was entered for is no longer
  /// offered. Nothing was written.
  NotOffered
}
