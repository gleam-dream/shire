//// Run a definition: submit commands, deliver the work they queued, and look
//// at what was recorded. A store is in memory, for tests, or on PostgreSQL.
////
//// `submit` runs one turn: load, decide, save and record, in one transaction.
//// The ID names the request. The same ID with the same command returns the
//// outcome recorded first, so a caller that got no answer sends it again.
//// `supervised` delivers queued work and deadlines in an application.
////
//// Every call that reaches the database checks first that it is at the
//// definition's `context.revision`, and answers `SchemaChanged` otherwise.
//// Only `compare` takes a definition at any revision.

import folio/context
import folio/error.{type Fault}
import folio/internal/engine
import folio/internal/meter
import folio/internal/moment
import folio/internal/protocol as p
import folio/internal/queries/sql as queries
import folio/internal/sql
import folio/port.{type Memory, type Postgres}
import folio/telemetry
import folio/workflow
import gleam/bool
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import pog

/// A store, in memory or on PostgreSQL. Both run the same turns.
pub type Store(mode) =
  engine.Store(mode)

/// What a submitted command, or a delivered one, came to.
pub type Outcome(answer, refusal) {
  Accepted(answer)
  Owed
  Refused(refusal)
}

/// What a turn recorded: the workflow that took it and its outcome. Each
/// workflow has its own answer and refusal types, so they are its encoded
/// text. An outlet's delivery is `Accepted("")` once its receiver
/// acknowledged it, and `Refused("")` if the workflow at the end of its link
/// refused it. So is that of a subscriber's copy. Why it did is in the receipt
/// there.
pub type Recorded {
  Recorded(workflow: String, outcome: Outcome(String, String))
}

/// Due work, as `ready` returns it. A ticket is tied to the open store that
/// returned it.
pub type Ticket =
  engine.Ticket

/// When the work is due, in the store's clock.
pub fn due(ticket: Ticket) -> Timestamp {
  engine.due(ticket) |> moment.timestamp
}

/// The name of the workflow the work is addressed to.
pub fn workflow(ticket: Ticket) -> String {
  engine.destination(ticket)
}

/// The work's ID: `audit_delivery` and `replay_delivery` find the turn that
/// consumed it.
pub fn id(ticket: Ticket) -> String {
  engine.work_id(ticket)
}

/// A memory store, for tests and simulation. `db` is the value its ports
/// load from and save to. Its clock starts at
/// `timestamp.unix_epoch` and moves only forward, with `at`.
pub fn memory(
  definition: context.Definition(Memory(db)),
  db: db,
) -> Store(Memory(db)) {
  engine.memory(definition, db)
}

/// The application's value, as the store's turns have left it.
pub fn data(store: Store(Memory(db))) -> db {
  engine.data(store)
}

/// The same store, checking its ports and rules. After each `save` the turn
/// loads again and faults with `Port` unless the state is the evolved one. What
/// that second `load` does to the database is taken back. A turn whose `load`
/// wrote a row, the first or the second time, in any table and also through a
/// function, ends with `Port` too.
/// `key`, `decide`, `evolve` and `react` run twice in a turn, and one that
/// gives something else the second time is the fault
/// `Port("react of order gave something else the second time")`: it reads a
/// clock, a random number or what another process changes, so a retry or a
/// replay would differ too. Wrap the store in every test that runs a port, on
/// both backends; not in production, where it doubles the reads and the rules.
/// It does not see:
///
/// - a rule that gives the same twice by chance, such as one that reads a
///   clock in whole seconds;
/// - a fact that `load` missed or read wrongly;
/// - what `load` does besides writing rows: a sequence that it moves, or what it
///   does on another connection;
/// - a mistake that `load` and `save` share;
/// - anything that `save` writes beside the state, such as a counter on
///   another row. That needs a test, and a query that compares the counter
///   with the rows it counts;
/// - in memory, a wrong `evolve`, if the port saves `after` as it is;
/// - a race.
pub fn checked(store: Store(m)) -> Store(m) {
  engine.check_saves(store)
}

/// The same store, whose calls take at most about this long each: the
/// wait for the instance's turn, for a place and for a connection, the turn
/// itself with its COMMIT, and every further attempt with its pause. A new
/// store has 10 seconds. At the limit a call answers
///
/// - `Busy` if nothing was committed, which it knows until COMMIT is sent;
/// - `Uncertain` if COMMIT was outstanding. The same ID tells which.
///
/// Folio waits no longer, but it does not interrupt your code: a port that
/// computes for a second without a query makes its call that much longer.
/// With 0 or less a call answers `Busy` at once, so what is left of a
/// request's own time can be passed as it is.
///
/// Give a caller its own: `runtime.within(store, duration.milliseconds(800))`.
/// `supervised` does not use the limit of its store.
pub fn within(store: Store(Postgres), limit: Duration) -> Store(Postgres) {
  engine.within(store, moment.milliseconds(limit))
}

/// The same store, reporting each of its calls to the `telemetry.observer` of
/// this name, once the call has given back its connection and its place. A
/// worker on it reports its deliveries as calls, and also when it starts,
/// quarantines an item or loses a page. Observe a store once, when it is
/// opened, not for each call.
pub fn observed(
  store: Store(Postgres),
  by name: process.Name(telemetry.Message),
) -> Store(Postgres) {
  engine.observed(store, name)
}

/// Move a memory store's clock to `now`. An earlier time than its clock is
/// `Invalid("time")`. A finer part than a millisecond is rounded up, as `arm`
/// rounds it, so a deadline is reached at its `due`. A PostgreSQL store has no
/// settable clock: the database stamps each turn with its own time.
pub fn at(
  store: Store(Memory(db)),
  now: Timestamp,
) -> Result(Store(Memory(db)), Fault) {
  engine.set_time(store, moment.unix(now))
}

/// The turn's time is the store's: a memory store's clock, or the database
/// clock read in the turn's own transaction.
pub fn submit(
  store: Store(m),
  id: String,
  address: workflow.Address(c, a, r),
  command: c,
) -> Result(#(Store(m), Outcome(a, r)), Fault) {
  use #(next, saved) <- result.try(engine.submit(store, id, address, command))
  use reply <- result.try(p.reply(saved))
  use outcome <- result.map(case reply {
    p.Yes(v) -> result.map(engine.answer(address, v), Accepted)
    p.No(v) -> result.map(engine.refusal(address, v), Refused)
    p.Later -> Ok(Owed)
  })
  #(next, outcome)
}

fn recorded(saved: p.Saved) -> Result(Recorded, Fault) {
  use reply <- result.map(p.reply(saved))
  let outcome = case reply {
    p.Yes(answer) -> Accepted(answer)
    p.Later -> Owed
    p.No(reason) -> Refused(reason)
  }
  Recorded(saved.message.target, outcome)
}

/// Run the application's own queries on a store: in one read-only snapshot,
/// behind the release fence, and tried again after contention or a lost
/// connection. PostgreSQL refuses a write in it with `Storage("25006")`.
/// `query` follows the rules that `folio/port` gives `load`, and may run
/// several times. Its failures end as a port's do.
///
///     runtime.read(store, port.rows(_, sql.accounts))
///
/// A plain query on the pool stays allowed and costs about a fifth. Use
/// `read` where old code could meet the tables of a new release, where a lost
/// connection must be retried, or where several queries must agree.
pub fn read(
  store: Store(Postgres),
  query: fn(port.Db(port.Reading)) -> Result(a, port.Failure),
) -> Result(a, Fault) {
  engine.read(store, query)
}

/// How a command that was `Owed` ended.
pub type Settlement(answer, refusal) {
  Open
  Settled(Result(answer, refusal))
}

/// What became of a submission that was `Owed`, by its message ID. None if
/// its turn owed nothing, or there is no such turn. An address of another
/// definition is a `Mismatch`, as in `submit`.
pub fn settlement(
  store: Store(m),
  id: String,
  address: workflow.Address(c, a, r),
) -> Result(Option(Settlement(a, r)), Fault) {
  use <- engine.owned(store, address)
  use found <- result.try(engine.obligation(store, id))
  case found {
    None -> Ok(None)
    Some(found) ->
      case engine.owes(address, found), found.settled {
        False, _ -> Error(error.ReusedId)
        True, None | True, Some(p.Later) -> Ok(Some(Open))
        True, Some(p.Yes(body)) ->
          engine.answer(address, body)
          |> result.map(fn(answer) { Some(Settled(Ok(answer))) })
        True, Some(p.No(body)) ->
          engine.refusal(address, body)
          |> result.map(fn(refusal) { Some(Settled(Error(refusal))) })
      }
  }
}

/// Work due by the store's time, oldest first.
pub fn ready(store: Store(m), limit: Int) -> Result(List(Ticket), Fault) {
  engine.ready(store, limit)
}

/// Returns the store and what the delivery recorded, with the answer or
/// refusal as encoded text. A redelivery of a committed ticket returns the
/// outcome recorded first.
pub fn deliver(
  store: Store(m),
  ticket: Ticket,
) -> Result(#(Store(m), Recorded), Fault) {
  use #(next, saved) <- result.try(engine.deliver(store, ticket))
  use recorded <- result.map(recorded(saved))
  #(next, recorded)
}

/// A recorded turn. `command` is the command's encoded text. `trace` is the
/// revision the turn ran at, with the state and facts it loaded if the port
/// is `recorded`. An audit is sensitive application data.
pub type Audit {
  Audit(
    recorded: Recorded,
    identity: String,
    command: String,
    time: Timestamp,
    trace: String,
  )
}

fn audited(found: Option(p.Saved)) -> Result(Option(Audit), Fault) {
  case found {
    None -> Ok(None)
    Some(saved) -> {
      use recorded <- result.map(recorded(saved))
      Some(Audit(
        recorded,
        saved.owner,
        saved.message.body,
        moment.timestamp(saved.time),
        saved.trace,
      ))
    }
  }
}

/// The recorded turn of a submission, by its message ID.
pub fn audit(store: Store(m), id: String) -> Result(Option(Audit), Fault) {
  result.try(engine.audit(store, id), audited)
}

/// The recorded turn that consumed a work item, by its work ID (`id`
/// of a ticket, or the ID in a worker event or a quarantine listing). An ID
/// is enough because the turn outlives its ticket and the open store.
/// Submissions are audited with `audit`; their IDs find nothing here.
pub fn audit_delivery(
  store: Store(m),
  id: String,
) -> Result(Option(Audit), Fault) {
  result.try(engine.audit_delivery(store, id), audited)
}

/// How a recorded turn compares with the current rules. For a port that is
/// `recorded`, replay recomputes the decision from the recorded command,
/// time, state and facts, and compares its reply, its evolved state and its
/// effects with the record.
///
/// Replay writes nothing, queues nothing and calls no receiver. A pruned
/// trace is `Error(TraceExpired)`. A record of which any part cannot be read is
/// `Error(Corrupt(_))`, and not `Diverged`.
pub type Replay {
  Reproduced
  Diverged
  /// The turn's port was not `recorded`, or it ran at another revision, under
  /// another number of `context.rules` or with other state and facts formats,
  /// where other rules may rightly decide differently, or an older release of
  /// Folio wrote the trace.
  InsufficientEvidence
  NotRecorded
}

fn replayed(replayed: engine.Replayed) -> Replay {
  case replayed {
    engine.Same -> Reproduced
    engine.Different -> Diverged
    engine.InsufficientEvidence -> InsufficientEvidence
    engine.Missing -> NotRecorded
  }
}

/// Compare the current rules with the recorded turn of a submission. No
/// live domain row is read, and no effects are delivered.
pub fn replay(store: Store(m), id: String) -> Result(Replay, Fault) {
  result.map(engine.replay(store, id), replayed)
}

/// Compare the current rules with the turn that consumed a work item, by its
/// work ID as in `audit_delivery`.
pub fn replay_delivery(store: Store(m), id: String) -> Result(Replay, Fault) {
  result.map(engine.replay_delivery(store, id), replayed)
}

/// Open the context for a definition, under the application role: no DDL.
/// The database must be at the definition's `context.revision` and hold
/// Folio's tables as this engine knows them, or the answer is
/// `SchemaChanged`. The first `open` at a revision records the formats of its
/// commands, answers and refusals; a later one with other formats at the same
/// revision is refused, because the new number was forgotten. Pending work is
/// not read: ask `compare`.
///
/// The pool must have started after the application `folio`, as one that the
/// application's own supervisor starts has. Folio makes the driver refuse an
/// integer that its column cannot hold, and a pool from before would store
/// another number: it is refused with `Internal`.
pub fn open(
  definition: context.Definition(Postgres),
  pool: process.Name(pog.Message),
) -> Result(Store(Postgres), Fault) {
  engine.open(definition, pool)
}

/// The same store, opened by its first call: for the other side of a `link`, so
/// that a sender starts, and serves everyone else, while that context is away
/// or at another release.
///
///     runtime.link(store, link, to: runtime.unopened(definition, pool))
///
/// Every call before that makes the checks of `open` first, within its own
/// limit, and answers what `open` would. So nothing runs on a database that was
/// not checked. Over a link `Busy`, `Standby` and `SchemaChanged` make the item
/// wait, where `queues` shows it, and any other fault counts.
///
/// A worker, and a link *from* this store, open it at once.
pub fn unopened(
  definition: context.Definition(Postgres),
  pool: process.Name(pog.Message),
) -> Store(Postgres) {
  engine.unopened(definition, pool)
}

/// Make a copy of a database a deployment of its own: a dump that is restored
/// beside the original, a clone, or a database made from a template. Call it on
/// the copy before `link`, `connect` and any worker. Folio cannot notice a copy
/// by itself, and a worker on one sends what the original sends too.
///
/// In one transaction the copy gets a new identity, so that what it sends from
/// then on is not taken for the original's. What waits in its outlets, events
/// that wait to be copied and copies for subscribers are quarantined with the
/// reason `copied`: the original sends those. The same name
/// again changes nothing, so a program that serves a copy may call this at
/// every start. Give each copy a name of its own, also a copy of a copy.
///
/// A database that takes the original's place needs nothing: a restored backup,
/// a failover or an upgrade in place.
pub fn detach(store: Store(Postgres), copy name: String) -> Result(Nil, Fault) {
  engine.detach(store, name)
}

/// Why a definition cannot take over from the code that serves a database
/// now, or serve beside it.
pub type Difference {
  /// Folio's tables are missing, of another version of Folio, or altered.
  Tables
  /// The database is at another revision than the definition.
  Revision(database: Int)
  /// The workflow's formats changed under the same revision.
  Formats(workflow: String)
  /// A pending item that the definition's codecs cannot read back exactly, or
  /// whose workflow it does not declare. A worker counts it as a failure and
  /// pauses it, and `resume` releases it after a repair.
  Unread(id: String, workflow: String)
  /// A recorded turn that the definition decides differently (`Diverged`), or
  /// whose recorded state or facts it reads in another format, or whose record
  /// it cannot read (`InsufficientEvidence`), under the same revision and rules. It is the
  /// latest one of its workflow, by its ID in the journal.
  Turn(id: String, workflow: String, replay: Replay)
}

/// `decided` is how many recorded turns were decided again. With 0, nothing
/// is known about the rules.
pub type Comparison {
  Comparison(differences: List(Difference), decided: Int)
}

/// Ask a definition about a database before it serves there. It reads the
/// installed revision, the formats, all pending work and the latest `turns`
/// receipts, 1 to 1000, and decides those again that ran under the
/// definition's own revision and rules and kept evidence.
///
/// It writes nothing, needs no open store and no right that a store does not,
/// and the database may be at any revision. Ask the new code before a release,
/// the old code before its down, and either again once the other nodes have
/// stopped.
///
/// It does not see a changed `load` or `save`, a codec that writes other text
/// under its old format, or anything about the application's own tables.
pub fn compare(
  definition: context.Definition(Postgres),
  pool: process.Name(pog.Message),
  turns turns: Int,
) -> Result(Comparison, Fault) {
  use #(found, decided) <- result.map(engine.compare(definition, pool, turns))
  let differences =
    list.map(found, fn(difference) {
      case difference {
        engine.Tables -> Tables
        engine.Revision(database) -> Revision(database)
        engine.Formats(workflow) -> Formats(workflow)
        engine.Unread(id, workflow) -> Unread(id, workflow)
        engine.Decided(id, workflow, replay) ->
          Turn(id, workflow, replayed(replay))
      }
    })
  Comparison(differences, decided)
}

pub type Backlog {
  Backlog(pending: Int, due: Int, paused: Int, oldest_due: Option(Timestamp))
}

pub type Quarantined {
  Quarantined(
    id: String,
    workflow: String,
    due: Timestamp,
    failures: Int,
    reason: String,
  )
}

/// Operational counts exclude message payloads. Pending includes paused
/// and future work. Due counts only items eligible for delivery now, so not
/// those that wait after a passing fault or for a message before them. `queues`
/// counts by receiver.
pub fn backlog(store: Store(Postgres)) -> Result(Backlog, Fault) {
  use tx <- engine.database(store)
  use rows <- result.try(sql.rows(tx, queries.backlog))
  case rows {
    [queries.BacklogRow(pending, due, paused, oldest)] ->
      Ok(Backlog(pending, due, paused, option.map(oldest, moment.timestamp)))
    _ -> Error(error.Internal("backlog"))
  }
}

pub fn quarantined(
  store: Store(Postgres),
  limit: Int,
) -> Result(List(Quarantined), Fault) {
  case limit >= 1 && limit <= 1000 {
    False -> Error(error.Invalid("limit"))
    True -> {
      use tx <- engine.database(store)
      use rows <- result.map(sql.rows(tx, queries.quarantined(_, limit)))
      use row <- list.map(rows)
      Quarantined(
        row.id,
        row.machine,
        moment.timestamp(row.due),
        row.failures,
        row.reason,
      )
    }
  }
}

/// Whom queued work is for.
pub type Queue {
  /// The context's own workflows: commands and deadlines.
  Own
  Outlet(name: String)
  /// Events that wait to be copied for their subscribers.
  Event(name: String)
  /// The copies of an event for a subscriber that this process has a link for.
  /// `name` is the subscriber's first one, as in the queue's own name,
  /// `order_placed/billing`. `event.overview` has the present name.
  Subscriber(event: String, name: String)
  /// Replies that another context has not fetched yet, by the name that
  /// `folio_reply:<context>:<deployment>:<outlet>` gives it.
  Reply(to: String)
  /// What this process has no receiver for: an outlet, a workflow or an event
  /// that its definition lacks, or a subscriber that it has no link for. **No
  /// worker of this release takes it.** It is another release's, or it was
  /// removed too early.
  Unserved(name: String)
}

/// What waits in a queue. `late` counts what is due and not paused, also while
/// it is postponed after a passing fault, and `oldest` is the due time of the
/// first of it. `reason` is what kept that one back at its last attempt, and
/// empty if it had none. It can be a receiver's own text.
///
/// `untaken` is since when the next item has been there to take, and None if
/// nothing can be taken now. A worker takes the next one within a few polls. So
/// if that was minutes ago, no running process serves this queue, or the one
/// that does is that far behind, and then `pending` falls.
///
/// `following` counts what `workflow.in_order` keeps back: it goes once the
/// message before it is gone, which may wait in another queue. If the oldest is
/// one of those, `reason` is `waits for ` and the ID of that message. Look for it
/// in `quarantined`.
pub type Queued {
  Queued(
    queue: Queue,
    pending: Int,
    late: Int,
    paused: Int,
    following: Int,
    oldest: Option(Timestamp),
    reason: String,
    untaken: Option(Timestamp),
  )
}

/// The backlog by receiver, which tells the one that is behind: first the
/// context's own work, then each outlet and event of the definition and each
/// subscriber that has a link here, also if nothing waits there, and then what
/// no worker of this process delivers. No turn has to run again for this look.
pub fn queues(store: Store(Postgres)) -> Result(List(Queued), Fault) {
  use rows <- result.map({
    use tx <- engine.aside(store)
    sql.rows(tx, queries.queues)
  })
  let served = engine.served(store)
  let known = list.flat_map(served, engine.queues_of)
  let others =
    list.map(rows, fn(row) { row.machine })
    |> list.filter(fn(name) { !list.contains(known, name) })
  let served = {
    use one <- list.map(served)
    case one {
      engine.Workflows(_) -> Own
      engine.AnOutlet(name) -> Outlet(name)
      engine.AnEvent(name) -> Event(name)
      engine.ASubscriber(event:, name:, ..) -> Subscriber(event, name)
    }
    |> queued(engine.queues_of(one), rows)
  }
  let others = {
    use name <- list.map(others)
    case p.target(name) {
      p.Replies -> Reply(name)
      p.Declared(_) | p.Copies(..) -> Unserved(name)
    }
    |> queued([name], rows)
  }
  list.append(served, others)
}

fn queued(
  queue: Queue,
  names: List(String),
  rows: List(queries.QueuesRow),
) -> Queued {
  let rows = list.filter(rows, fn(row) { list.contains(names, row.machine) })
  let sum = fn(count) { list.fold(rows, 0, fn(sum, row) { sum + count(row) }) }
  let first = fn(when: fn(queries.QueuesRow) -> Option(Int)) {
    list.filter_map(rows, fn(row) {
      use ms <- result.map(option.to_result(when(row), Nil))
      #(ms, row.reason)
    })
    |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
    |> list.first
    |> option.from_result
  }
  let time = option.map(_, fn(found: #(Int, String)) {
    moment.timestamp(found.0)
  })
  let oldest = first(fn(row) { row.oldest })
  Queued(
    queue:,
    pending: sum(fn(row) { row.pending }),
    late: sum(fn(row) { row.late }),
    paused: sum(fn(row) { row.paused }),
    following: sum(fn(row) { row.following }),
    oldest: time(oldest),
    reason: option.map(oldest, fn(found) { found.1 }) |> option.unwrap(""),
    untaken: time(first(fn(row) { row.untaken })),
  )
}

/// Repair the underlying problem before resuming the original ID. An item that
/// was paused because of the chain that led to it begins a new one.
pub fn resume(store: Store(Postgres), id: String) -> Result(Nil, Fault) {
  use tx <- engine.database(store)
  use count <- result.try(sql.count(tx, queries.resume(_, id)))
  case count {
    1 -> Ok(Nil)
    _ -> Error(error.Obsolete)
  }
}

/// `resume` every item that is paused for this reason, as `quarantined` gives
/// it, and return how many. Repair the cause first.
///
/// It goes through the queue once, in pages with a transaction each. An item
/// that fails and is paused again meanwhile stays paused, so the call ends also
/// if the cause is still there. After a fault the pages before it are resumed,
/// and the same call goes on with the rest.
pub fn resume_all(
  store: Store(Postgres),
  paused_for reason: String,
) -> Result(Int, Fault) {
  resume_after(store, reason, "", 0)
}

fn resume_after(
  store: Store(Postgres),
  reason: String,
  after: String,
  resumed: Int,
) -> Result(Int, Fault) {
  use rows <- result.try({
    use tx <- engine.aside(store)
    sql.rows(tx, queries.resume_all(_, reason, after))
  })
  case rows {
    [queries.ResumeAllRow(resumed: n, last: Some(last))] ->
      resume_after(store, reason, last, resumed + n)
    _ -> Ok(resumed)
  }
}

/// Offer a message of an outlet, or a subscriber's copy of an event, again that
/// was delivered before, by the ID of its receipt here, `work:…`. It is for a
/// receiver that has lost it, as after the restore of an older backup.
///
/// The receiver gets the message under the ID that it had, so one that still
/// has it takes it for a repeat. Over a `link.request` the answer comes back
/// too, at once or when it is settled, if this context does not have it yet.
/// Nothing here changes otherwise, and it may be done again after any fault.
///
/// `Obsolete` means that no delivered message has this ID: one that still
/// waits is the worker's, or `resume`'s. The store must have the outlet's link
/// or receiver, and needs no worker.
pub fn send_again(store: Store(Postgres), id: String) -> Result(Nil, Fault) {
  engine.send_again(store, id)
}

/// The store's time: a memory store's clock, or the database clock, the time
/// PostgreSQL turns are stamped with. Both count whole milliseconds.
pub fn now(store: Store(m)) -> Result(Timestamp, Fault) {
  engine.now(store) |> result.map(moment.timestamp)
}

// Postpone an item after a transient fault without counting it towards
// quarantine. The delay grows with how late the item already is, so repeated
// transient faults back off geometrically without a stored attempt count.
// It counts from the database clock when the failure is recorded, here and in
// `failed`: a receiver or a turn may have taken longer than the delay itself.
// `fetched` is the poll's time: an item another worker has already
// postponed or counted since is available later than that, so it is left
// alone.
fn defer(
  store: Store(Postgres),
  ticket: Ticket,
  fetched: Int,
  reason: String,
) -> Result(Nil, Fault) {
  use tx <- engine.database(store)
  sql.count(tx, queries.postpone(_, engine.work_id(ticket), fetched, reason))
  |> result.replace(Nil)
}

fn failed(
  store: Store(Postgres),
  ticket: Ticket,
  fetched: Int,
  reason: String,
) -> Result(Bool, Fault) {
  use tx <- engine.database(store)
  // Count an observed failure once even if two replicas raced the same ID:
  // the first to record it moves availability past the poll's time.
  // Renewing a deadline changes its ID and cannot inherit this failure.
  use rows <- result.map(
    sql.rows(tx, queries.fail(
      _,
      engine.work_id(ticket),
      fetched,
      reason,
      p.longest_chain,
    )),
  )
  rows == [queries.FailRow(paused: True)]
}

@external(erlang, "folio_poller", "safe_delivery")
fn safe_delivery(work: fn() -> Result(a, Fault)) -> Result(a, Fault)

@external(erlang, "folio_poller", "protect")
fn protect(work: fn() -> a) -> Result(a, Nil)

@external(erlang, "folio_poller", "join")
fn join(lanes: List(fn() -> a), died: a) -> List(a)

// Tickets per page query. Bounds page staleness and the unstarted tail
// dropped when a worker stops mid page (those rows stay durable).
const batch_size = 16

// Deliveries before the scan restarts at the oldest due item, so retried
// or late-inserted work behind the cursor is reached under a growing backlog.
const pass_limit = 64

// Periodically visit the oldest due page without losing the scan cursor.
// A long run of transient failures at the front cannot hide later items.
type Poll {
  Poll(
    cursor: Option(Ticket),
    batch: List(#(Int, Ticket)),
    pass: Int,
    errors: Int,
  )
}

const fresh = Poll(None, [], 0, 0)

fn step(
  store: Store(Postgres),
  poll: Poll,
  idle: Int,
  signs: Signs,
) -> Result(#(Poll, Int), Fault) {
  use <- bool.guard(signs.halted(), Ok(#(poll, idle)))
  case poll.batch {
    [_, ..] as page -> {
      use delay <- result.map(deliver_page(store, page, idle, signs))
      #(Poll(..poll, batch: [], pass: poll.pass + list.length(page)), delay)
    }
    [] -> {
      let revisit = poll.pass >= pass_limit
      let cursor = case revisit {
        True -> None
        False -> poll.cursor
      }
      use tickets <- result.map(engine.poll(store, batch_size, cursor))
      case tickets, cursor {
        [], Some(_) -> #(fresh, 0)
        [], None -> #(fresh, idle)
        _, _ -> {
          let last =
            option.map(option.from_result(list.last(tickets)), fn(item) {
              item.1
            })
          case revisit {
            True -> #(Poll(..poll, batch: tickets, pass: 0), 0)
            False -> #(Poll(..poll, cursor: last, batch: tickets), 0)
          }
        }
      }
    }
  }
}

// A page is split into lanes, one per workflow instance, in due order.
// Lanes run concurrently; a lane delivers its items one at a time and
// stops at its first fault, so within a page an instance never sees a later
// item after an earlier one failed. Every lane is joined before the page
// returns, even after one lane fails, so the next poll, or a stop, waits
// for every turn and receiver call of this page.
fn deliver_page(
  store: Store(Postgres),
  page: List(#(Int, Ticket)),
  idle: Int,
  signs: Signs,
) -> Result(Int, Fault) {
  lanes(store, page)
  |> list.map(fn(lane) {
    fn() {
      case protect(fn() { run_lane(store, lane, idle, signs) }) {
        Ok(outcome) -> outcome
        Error(Nil) -> Error(page_lost)
      }
    }
  })
  |> join(Error(page_lost))
  |> list.try_fold(0, fn(delay, outcome) {
    use lane_delay <- result.map(outcome)
    int.max(delay, lane_delay)
  })
}

// After an item: go on with the lane, or stop it and have the worker wait
// this long before its next poll.
type Next {
  Continue
  Stop(delay: Int)
}

fn run_lane(
  store: Store(Postgres),
  lane: List(#(Int, Ticket)),
  idle: Int,
  signs: Signs,
) -> Result(Int, Fault) {
  case lane, signs.halted() {
    [], _ -> Ok(0)
    // A stopping worker starts no further item; the rest stays pending.
    _, True -> Ok(0)
    [#(t, ticket), ..rest], False -> {
      use next <- result.try(attempt(store, ticket, t, idle, signs.woken))
      case next {
        Continue -> run_lane(store, rest, idle, signs)
        Stop(delay) -> Ok(delay)
      }
    }
  }
}

fn lanes(
  store: Store(Postgres),
  page: List(#(Int, Ticket)),
) -> List(List(#(Int, Ticket))) {
  let #(order, grouped) =
    list.fold(page, #([], dict.new()), fn(acc, item) {
      let #(order, grouped) = acc
      let key = lane_key(store, item.1)
      case dict.get(grouped, key) {
        Ok(items) -> #(order, dict.insert(grouped, key, [item, ..items]))
        Error(Nil) -> #([key, ..order], dict.insert(grouped, key, [item]))
      }
    })
  list.reverse(order)
  |> list.map(fn(key) {
    dict.get(grouped, key) |> result.unwrap([]) |> list.reverse
  })
}

// A page's lanes: one per workflow instance, and one per ticket whose
// instance cannot be derived. The tag keeps the two apart, so an unreadable
// ticket never shares a lane with a real instance.
type Lane {
  Instance(owner: String)
  Unreadable(work: String)
}

// Deriving the lane runs application code: the command's decoder, its
// canonical re-encoding and the key function. If any of them fails or
// raises, the ticket gets a lane of its own; its delivery fails the same
// way inside the protected attempt and is counted like any other callback
// failure, while valid siblings go on.
fn lane_key(store: Store(Postgres), ticket: Ticket) -> Lane {
  case protect(fn() { engine.lane_of(store, ticket) }) {
    Ok(Ok(owner)) -> Instance(owner)
    Ok(Error(Nil)) | Error(Nil) -> Unreadable(engine.work_id(ticket))
  }
}

// What the worker does with a failed delivery. Every fault is named, so a
// new kind of fault needs a decision here.
type Handling {
  // Another worker consumed the item first.
  Skip
  // The store cannot serve this definition: report and back off the worker.
  Halt
  // A later attempt can clear it: postpone without counting, and keep the
  // reason for `queues`.
  Postpone(reason: String)
  // Count towards quarantine, with this reason.
  Count(reason: String)
}

fn handling(fault: Fault) -> Handling {
  let reason = meter.reason(fault)
  case fault {
    error.Obsolete -> Skip
    error.SchemaChanged -> Halt
    // Contention is retried inside the attempt and surfaces as Busy.
    error.Busy | error.Uncertain | error.Standby -> Postpone(reason)
    error.Storage(code) ->
      case engine.transient(code) {
        True -> Postpone(reason)
        False -> Count(reason)
      }
    // The receiver's own answer, never one of this context's faults.
    error.Unacknowledged(error.RetryLater(_)) -> Postpone(reason)
    error.Unacknowledged(error.Rejected(_)) -> Count(reason)
    // Another worker took it and an erasure followed: then there is no item to
    // count for. Or it is here again, because the turn that queued it was
    // forgotten and ran again. It would come back at every poll.
    error.Erased -> Count(reason)
    error.Internal(_)
    | error.Corrupt(_)
    | error.CallbackFailed
    | error.Port(_)
    | error.Mismatch(_)
    | error.Unbound(_)
    | error.TraceExpired
    | error.Constraint(_)
    | error.Invalid(_)
    | error.DuplicateDeadline(_)
    | error.ReusedId
    | error.TooEarly
    | error.LongChain -> Count(reason)
  }
}

// How a page ends that gave no answer. It is no fault of the store, whose
// calls report their own.
const page_lost = error.Internal("delivery page")

fn attempt(
  store: Store(Postgres),
  ticket: Ticket,
  t: Int,
  idle: Int,
  woken: fn() -> Nil,
) -> Result(Next, Fault) {
  let delivery =
    safe_delivery(fn() {
      use #(_, saved) <- result.try(engine.deliver(store, ticket))
      recorded(saved)
    })
  case delivery {
    Ok(_) -> {
      // What follows it may be in the queue of a loop that has found nothing.
      case engine.work(ticket).line {
        Some(_) -> woken()
        None -> Nil
      }
      Ok(Continue)
    }
    Error(fault) ->
      case handling(fault) {
        Skip -> Ok(Continue)
        Halt -> Error(fault)
        Postpone(reason) -> postpone(store, ticket, t, reason, idle)
        // Back off, then pause the item, so later work keeps flowing.
        Count(reason) ->
          case failed(store, ticket, t, reason) {
            Ok(False) -> Ok(Stop(0))
            Ok(True) -> {
              quarantined_now(store, ticket, fault)
              Ok(Stop(0))
            }
            // One failure that cannot be recorded must not end the page.
            Error(_) ->
              postpone(
                store,
                ticket,
                t,
                "a failure that was not recorded",
                idle,
              )
          }
      }
  }
}

fn quarantined_now(
  store: Store(Postgres),
  ticket: Ticket,
  fault: Fault,
) -> Nil {
  use context <- engine.report(store)
  telemetry.Quarantined(
    context:,
    workflow: p.label(engine.destination(ticket)),
    work: engine.work_id(ticket),
    fault: meter.label(fault),
  )
}

// A deferred item stops its lane without slowing the worker. If the deferral
// itself fails, the worker waits a poll interval before trying again.
fn postpone(
  store: Store(Postgres),
  ticket: Ticket,
  t: Int,
  reason: String,
  idle: Int,
) -> Result(Next, Fault) {
  case defer(store, ticket, t, reason) {
    Ok(Nil) -> Ok(Stop(0))
    Error(_) -> Ok(Stop(idle))
  }
}

fn turn(
  store: Store(Postgres),
  lost: fn() -> Nil,
  poll: Poll,
  poll_ms: Int,
  signs: Signs,
) -> #(Poll, Int) {
  let outcome = case protect(fn() { step(store, poll, poll_ms, signs) }) {
    Ok(outcome) -> outcome
    Error(Nil) -> Error(page_lost)
  }
  case outcome {
    Ok(#(next, delay)) -> #(Poll(..next, errors: 0), delay)
    Error(fault) -> {
      case fault == page_lost {
        True -> lost()
        False -> Nil
      }
      // Capped exponential backoff while polling keeps failing.
      let errors = int.min(poll.errors + 1, 10)
      let backoff = poll_ms * int.bitwise_shift_left(1, errors - 1)
      #(
        Poll(..fresh, errors: errors),
        int.min(int.max(poll_ms, 30_000), backoff),
      )
    }
  }
}

/// What a page and its worker tell each other: whether the worker stops, and
/// that the loops of the first list should look again now.
type Signs {
  Signs(halted: fn() -> Bool, woken: fn() -> Nil)
}

type Tick =
  fn(Poll, fn() -> Bool, fn() -> Nil) -> #(Poll, Int)

@external(erlang, "folio_poller", "start")
fn start_worker(
  initial: Poll,
  lost: fn() -> Nil,
  own: List(Tick),
  others: List(Tick),
) -> actor.StartResult(Nil)

/// Install this child under an existing OTP supervisor after the pool.
/// Each poll delivers its page in concurrent lanes, one per workflow
/// instance; within a page an instance sees its items one at a time in due
/// order, and a lane stops at its first fault. Transient faults postpone an
/// item without counting it; other faults count towards quarantine.
///
/// Work of one instance is not always done in due order. While an item is
/// postponed or quarantined, later items of its instance are delivered and
/// overtake it. `decide` must expect either order, but for messages that
/// `workflow.in_order` sent.
///
/// Each outlet and each subscriber has a loop of its own beside that of the
/// context's own work, which also copies events. So has each other context that
/// may owe this one a reply. One that is stopped, slow or far behind delays
/// nothing in the others. `queues` tells which it is.
///
/// The worker does not use the limit that `within` gave the store. An item
/// that meets contention keeps the next page of its queue waiting, so the worker
/// postpones it after five attempts, or when none could begin within 5 s. A turn that
/// has begun may take its own 5 s.
///
/// To see what the worker does, give it a store that is `observed`.
///
/// `poll` is how long it waits after it found nothing due, from a millisecond to
/// a minute.
///
/// On shutdown the worker starts no new poll or item, waits up to 8 s for
/// the current page and then kills it; unfinished work stays pending.
pub fn supervised(
  store: Store(Postgres),
  poll poll: Duration,
) -> supervision.ChildSpecification(Nil) {
  let poll_ms = moment.milliseconds(poll)
  let store = engine.working(store)
  supervision.worker(fn() {
    use Nil <- result.try(runnable(store, poll_ms))
    let lost = fn() { engine.report(store, telemetry.PageLost) }
    // A page waits for its slowest item. So each receiver has a loop of its
    // own, and one that is away or slow holds nothing else back.
    let ticking = fn(queue) {
      fn(poll, halted, woken) {
        turn(queue, lost, poll, poll_ms, Signs(halted, woken))
      }
    }
    let #(own, others) = engine.loops(store)
    use started <- result.map(start_worker(
      fresh,
      lost,
      list.map(own, ticking),
      list.map(others, ticking),
    ))
    engine.report(store, telemetry.WorkerStarted)
    started
  })
  |> supervision.timeout(10_000)
}

fn runnable(
  store: Store(Postgres),
  poll_ms: Int,
) -> Result(Nil, actor.StartError) {
  case engine.connected(store) && poll_ms >= 1 && poll_ms <= 60_000 {
    True ->
      engine.prepared(store)
      |> result.map_error(fn(fault) {
        actor.InitFailed("the store does not open: " <> meter.label(fault))
      })
    False ->
      Error(actor.InitFailed("connect all outlets and poll every 1 ms to 60 s"))
  }
}

pub opaque type Runner {
  Runner(supervisor: process.Pid)
}

/// Start a linked supervisor for a single context. Use `supervised` for
/// several contexts in your application's OTP tree.
pub fn start(
  store: Store(Postgres),
  poll poll: Duration,
) -> actor.StartResult(Runner) {
  use Nil <- result.try(runnable(store, moment.milliseconds(poll)))
  use started <- result.map(
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(supervised(store, poll:))
    |> supervisor.start,
  )
  actor.Started(started.pid, Runner(started.pid))
}

@external(erlang, "folio_poller", "stop")
fn stop_supervisor(pid: process.Pid) -> Result(Nil, Fault)

/// Stop a runner returned by `start`: `runtime.stop(started.data)`.
pub fn stop(runner: Runner) -> Result(Nil, Fault) {
  stop_supervisor(runner.supervisor)
}

/// The receiver runs outside the database transaction. It must deduplicate
/// by the supplied stable ID, which is the same on every call for an item.
/// Return `Ok(Nil)` only after durable acknowledgement. A crash between
/// acknowledgement and local commit can cause another call. Answer
/// `RetryLater(reason)` to be called again later, with a growing delay and
/// without counting towards quarantine, or `Rejected(reason)` to count the
/// failure; an exception counts too. A receiver that forwards to another
/// context maps that context's fault to one of these itself.
///
/// The time is that of the turn which offers the item, by this context's
/// database. It is another one at each call, and no time of the receiver's.
pub fn connect(
  store: Store(Postgres),
  outlet: workflow.Outlet(c),
  receiver: fn(String, c, Timestamp) -> Result(Nil, error.Declined),
) -> Result(Store(Postgres), Fault) {
  engine.connect(store, outlet, receiver)
}

/// Serve one of `store`'s outlets by a link to the context in `to`, instead of
/// a receiver written by hand, or subscribe that context to one of its events
/// (`event.subscribe`). While the other context is busy, unreachable or
/// being released, the item waits and is tried again; any other fault there
/// counts towards quarantine. The two may share a database and a pool: a
/// delivery holds no connection while it waits for the other side.
///
/// If a `link.request` is owed its answer, the worker of `store` also polls the
/// other context's queue for the reply, in a loop of its own.
pub fn link(
  store: Store(Postgres),
  link: engine.Link,
  to other: Store(Postgres),
) -> Result(Store(Postgres), Fault) {
  engine.link(store, link, other)
}

/// Remove the traces of at most `limit` receipts that were written longer ago
/// than `older_than`, by the database clock, and return how many. A receipt
/// keeps its ID, command, time and outcome, so it still answers a repeated ID.
/// Its replay is then `TraceExpired`.
pub fn prune_traces(
  store: Store(Postgres),
  older_than age: Duration,
  limit limit: Int,
) -> Result(Int, Fault) {
  batch(store, moment.milliseconds(age), limit, queries.prune_traces)
}

/// What an erasure did, and what it could not finish.
pub type Erasure {
  Erasure(
    /// Receipts erased by this call.
    erased: Int,
    /// What concerns the person and is not over: pending work, quarantined or
    /// not, requests that still owe their answer, and replies that nobody has
    /// taken. By ID, as in `audit_delivery`.
    waiting: List(String),
    /// Workflows with a command that `about` could not read. Something about
    /// the person may be in it.
    unread: List(String),
  )
}

/// Erase what Folio keeps of the turns and messages that `about` picks. It is
/// given the name of a workflow, outlet or event, a command, and the time of its turn
/// or when it is due, and answers whether to erase it, or `Error(Nil)` if it
/// cannot tell. So it can pick a person, and also an age.
///
/// Of a receipt, a digest of its ID and the time it was written are left. The
/// message does not run again: whoever sends it hears `Error(Erased)`,
/// whatever its command. The command, the outcome, the trace, the instance's
/// key and what it owed are gone.
///
/// If the context declares events, delete the person from its own tables first.
/// Then each call begins by waiting for the pages of `event.import_past` that
/// are open: one that read the person has queued them, and this call finds that;
/// a later one does not read them. The wait needs the right to `UPDATE`
/// `folio_subscriptions`. It gives `Busy` if a page stays open.
///
/// Call it again until it gives `Erasure(0, [], [])`: then nothing that was
/// recorded or queued before that call is left. It may be interrupted, and run
/// beside turns, workers and itself.
pub fn erase(
  store: Store(Postgres),
  about about: fn(String, String, Timestamp) -> Result(Bool, Nil),
) -> Result(Erasure, Fault) {
  use #(erased, waiting, unread) <- result.map(
    engine.erase(store, fn(name, command, ms) {
      about(name, command, moment.timestamp(ms))
    }),
  )
  Erasure(erased, waiting, unread)
}

/// Delete at most `limit` erased receipts that were written longer ago than
/// `older_than`, and return how many. **A message whose ID is forgotten
/// runs again if it is sent again.** What it queues then keeps its old IDs: those
/// that still have receipts count as done, and with another message they are
/// quarantined. The copy of an event counts as done with any message. Nothing
/// else in Folio forgets an ID.
pub fn forget(
  store: Store(Postgres),
  older_than age: Duration,
  limit limit: Int,
) -> Result(Int, Fault) {
  batch(store, moment.milliseconds(age), limit, queries.forget)
}

fn batch(
  store: Store(Postgres),
  older_than_ms: Int,
  limit: Int,
  run: fn(pog.Connection, Int, Int) -> Result(pog.Returned(Nil), pog.QueryError),
) -> Result(Int, Fault) {
  case
    older_than_ms > 0
    && older_than_ms <= 3_155_760_000_000
    && limit > 0
    && limit <= 1000
  {
    False -> Error(error.Invalid("retention"))
    True -> {
      use tx <- engine.database(store)
      sql.count(tx, run(_, older_than_ms, limit))
    }
  }
}
