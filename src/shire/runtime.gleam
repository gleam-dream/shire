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

import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/pair
import gleam/result
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import pog
import shire/context
import shire/error.{type Fault}
import shire/internal/engine
import shire/internal/meter
import shire/internal/moment
import shire/internal/page
import shire/internal/protocol as p
import shire/internal/queries/sql as queries
import shire/internal/sql
import shire/port.{type Memory, type Postgres}
import shire/telemetry
import shire/workflow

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
/// `Port("react of order gave something else the second time")`, because a retry
/// or a replay would differ too. It reads a clock, a random number or what
/// another process changes. Wrap the store in every test that runs a port, on
/// both backends; not in production, where it doubles the reads and the rules.
/// It does not see:
///
/// - a rule that is not pure and gives the same twice, such as one that reads a
///   clock in whole seconds, or writes to a log;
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
/// Shire waits no longer, but it does not interrupt your code: a port that
/// computes for a second without a query makes its call that much longer.
/// With 0 or less a call answers `Busy` at once, so what is left of a
/// request's own time can be passed as it is.
///
/// Give a caller its own: `runtime.within(store, duration.milliseconds(800))`.
/// `supervised` does not use the limit of its store.
pub fn within(store: Store(Postgres), limit: Duration) -> Store(Postgres) {
  engine.within(store, moment.milliseconds(limit))
}

/// The same store, whose context runs at most this many transactions at once on
/// its pool, in this VM. A new store allows 16. The context starts with eight, or
/// with this number if that is less, and gets the others while few attempts are
/// lost to conflicts.
///
/// More help if turns mostly wait, for a slow COMMIT or a network, and hardly
/// meet each other's rows. Each may hold a connection, so give the pool as many.
/// More places also bring more conflicts: measure before you go above 32. Fewer
/// leave connections to other contexts on the pool.
///
/// Give every store of the context on this pool the same number, the one that
/// `supervised` opens too. They share the places, and a call narrows the context
/// to what its own store allows. Less than 1 counts as 1, more than 256 as 256.
///
/// A worker keeps its 16 lanes for each queue, whatever the places.
pub fn places(store: Store(Postgres), at_most most: Int) -> Store(Postgres) {
  engine.places(store, most)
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
/// `query` follows the rules that `shire/port` gives `load`, and may run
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
  /// where other rules may rightly decide differently.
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
/// Shire's tables as this engine knows them, or the answer is
/// `SchemaChanged`. The first `open` at a revision records the formats of its
/// commands, answers and refusals; a later one with other formats at the same
/// revision is refused, because the new number was forgotten. Pending work is
/// not read. Use `compare` before a release. The first successful open
/// initializes a missing deployment ID. Verify a restored database's
/// original ID before opening it or allowing outbound work.
///
/// The pool must have started after the application `shire`, as one that the
/// application's own supervisor starts has. Shire makes the driver refuse an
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
/// the copy before `link`, `connect` and any worker. Shire cannot notice a copy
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
  /// Shire's tables are missing, of another version of Shire, or altered.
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
  /// it cannot read (`InsufficientEvidence`), under the same revision and rules.
  /// It is the latest one of its workflow, by its ID in the journal.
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
  /// The queue's own name is `order_placed/billing`.
  Subscriber(event: String, name: String)
  /// Replies that another context has not fetched yet, by the name that
  /// `shire_reply:<context>:<deployment>:<outlet>` gives it.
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

/// Offer a completed outlet delivery or subscriber copy again by its
/// receipt ID (`work:…`). The store uses the current receiver and the
/// original ID. Verify the original destination, delivery kind and order
/// before calling. A different receiver can apply the work again.
///
/// For a `link.request` a recorded answer may return immediately. A pending
/// obligation can answer later. Check the recipient's outcome separately.
/// `Ok(Nil)` does not tell you whether the recipient accepted the command.
///
/// `Obsolete` means that no delivered message has this ID: one that still
/// waits is the worker's, or `resume`'s. The store must have the outlet's link
/// or receiver, and needs no worker.
pub fn send_again(store: Store(Postgres), id: String) -> Result(Nil, Fault) {
  engine.send_again(store, id)
}

/// The requests of an outlet that were delivered and whose answer has not come
/// back to this context, by the IDs of their receipts here, `work:…`: those that
/// the other context still owes, and those whose answer was lost. It is empty for
/// an outlet that asks for none, and for one that has no `link.request` yet.
///
/// The list uses the first link time to distinguish prior manual deliveries.
/// Check the responder too after a clock change or receiver transition.
/// An empty list does not mean that all queued replies were acknowledged.
///
/// For a verified request, `send_again` can recover an answer. If nobody can answer
/// any more, give the request one yourself: submit to the link's reply address
/// under the message ID `shire:<context>:<ID>:reply`.
///
/// It reads every receipt, a part at a time, so it can miss what is delivered
/// while it runs. What still waits in the outlet's queue is not in it.
pub fn unanswered(
  store: Store(Postgres),
  outlet: workflow.Outlet(c),
) -> Result(List(String), Fault) {
  engine.unanswered(store, outlet)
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

@external(erlang, "shire_poller", "safe_delivery")
fn safe_delivery(work: fn() -> Result(a, Fault)) -> Result(a, Fault)

@external(erlang, "shire_poller", "protect")
fn protect(work: fn() -> a) -> Result(a, Nil)

// The lanes of `shire/internal/page`: one per workflow instance, and one per
// ticket whose instance cannot be derived. The tag keeps the two apart, so an
// unreadable ticket never shares a lane with a real instance.
type Lane {
  Instance(owner: String)
  Unreadable(work: String)
}

// Deriving the lane runs application code: the command's decoder, its
// canonical re-encoding and the key function. If any of them fails or
// raises, the ticket gets a lane of its own; its delivery fails the same
// way inside the protected attempt and is counted like any other callback
// failure, while valid siblings go on. What `protect` cannot catch is the
// page's to notice.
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
    // One that links again clears it, and until then no event is copied.
    error.Unlinked(_) -> Postpone(reason)
    // Contention is retried inside the attempt and surfaces as Busy.
    error.Busy | error.Uncertain | error.Standby -> Postpone(reason)
    error.Storage(code) ->
      case engine.transient(code) {
        True -> Postpone(reason)
        False -> Count(reason)
      }
    // The receiver's own answer, never one of this context's faults.
    error.Unacknowledged(error.RetryLater(_)) | error.Unanswered ->
      Postpone(reason)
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

// How a page ends whose look gave no answer. It is no fault of the store, whose
// calls report their own.
const page_lost = error.Internal("delivery page")

/// How long after its start a delivery is ended that has not returned. All that
/// it does ends within `sql.longest`: an attempt loses its connection then, a
/// receiver's call is ended, and each turn of a link has the same end. So after
/// that nothing of it can commit, whatever its code still does. The rest is for
/// a machine that is too busy to run it.
fn delivery_ms() -> Int {
  sql.longest(sql.worker) + 3000
}

fn attempt(
  store: Store(Postgres),
  ticket: Ticket,
  woken: fn() -> Nil,
) -> Result(Nil, Fault) {
  use _ <- result.map(
    safe_delivery(fn() {
      use #(_, saved) <- result.try(engine.deliver(store, ticket))
      recorded(saved)
    }),
  )
  // What follows it may be in the queue of a loop that has found nothing.
  case engine.work(ticket).line {
    Some(_) -> woken()
    None -> Nil
  }
}

fn settle(
  store: Store(Postgres),
  ticket: Ticket,
  t: Int,
  idle: Int,
  failure: page.Failure(Fault),
) -> Result(page.Next, Fault) {
  // Back off, then pause the item, so later work keeps flowing.
  let count = fn(reason, label) {
    case failed(store, ticket, t, reason) {
      Ok(False) -> Ok(page.Stop(0))
      Ok(True) -> {
        quarantined_now(store, ticket, label)
        Ok(page.Stop(0))
      }
      // One failure that cannot be recorded must not end the page.
      Error(_) ->
        postpone(store, ticket, t, "a failure that was not recorded", idle)
    }
  }
  case failure {
    page.Died -> count("died", "died")
    page.Endless -> count("did not return", "did not return")
    page.Fault(fault) ->
      case handling(fault) {
        Skip -> Ok(page.Continue)
        Halt -> Error(fault)
        Postpone(reason) -> postpone(store, ticket, t, reason, idle)
        Count(reason) -> count(reason, meter.label(fault))
      }
  }
}

fn quarantined_now(
  store: Store(Postgres),
  ticket: Ticket,
  fault: String,
) -> Nil {
  use context <- engine.report(store)
  telemetry.Quarantined(
    context:,
    workflow: p.label(engine.destination(ticket)),
    work: engine.work_id(ticket),
    fault:,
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
) -> Result(page.Next, Fault) {
  case defer(store, ticket, t, reason) {
    Ok(Nil) -> Ok(page.Stop(0))
    Error(_) -> Ok(page.Stop(idle))
  }
}

fn turn(
  store: Store(Postgres),
  lost: fn() -> Nil,
  errors: Int,
  poll_ms: Int,
  signs: Signs,
) -> #(Int, Int) {
  let rules =
    page.Rules(
      look: fn(after) {
        engine.poll(store, page.size, option.map(after, pair.second))
      },
      order: fn(a: Item, b: Item) { engine.in_queue(a.1, b.1) },
      lane: fn(item: Item) { lane_key(store, item.1) },
      deliver: fn(item: Item) { attempt(store, item.1, signs.woken) },
      limit: delivery_ms(),
      failed: fn(item: Item, failure) {
        settle(store, item.1, item.0, poll_ms, failure)
      },
      lost: page_lost,
      halted: signs.halted,
      idle: poll_ms,
    )
  case page.step(rules) {
    Ok(delay) -> #(0, delay)
    Error(fault) -> {
      case fault == page_lost {
        True -> lost()
        False -> Nil
      }
      // Capped exponential backoff while polling keeps failing.
      let errors = int.min(errors + 1, 10)
      let backoff = poll_ms * int.bitwise_shift_left(1, errors - 1)
      #(errors, int.min(int.max(poll_ms, 30_000), backoff))
    }
  }
}

/// An item with the time at which it was found.
type Item =
  #(Int, Ticket)

/// What a page and its worker tell each other: whether the worker stops, and
/// that the loops of the first list should look again now.
type Signs {
  Signs(halted: fn() -> Bool, woken: fn() -> Nil)
}

/// Given how many pages in a row ended with a fault, run one. Gives the same, and
/// how long the loop waits then.
type Tick =
  fn(Int, fn() -> Bool, fn() -> Nil) -> #(Int, Int)

@external(erlang, "shire_poller", "start")
fn start_worker(
  errors: Int,
  work: fn() -> #(fn() -> Nil, List(Tick), List(Tick)),
) -> actor.StartResult(Nil)

/// Install this child under an existing OTP supervisor after the pool.
/// It delivers due items in up to 16 lanes side by side, one per workflow
/// instance, and lanes that are free take the next. For an outlet that is the
/// instance at the other end of its link, or the name that `connect` gives. An
/// instance sees its items
/// one at a time, and a lane stops at its first fault. Transient faults
/// postpone an item without counting it; other faults count towards quarantine.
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
/// that meets contention keeps a lane from the others, so the worker postpones it
/// after ten attempts, five if they waited for a lock, or when none could begin
/// within 5 s. A turn that has begun may take its own 5 s.
///
/// To see what the worker does, give it a store that is `observed`.
///
/// `poll` is how long it waits after it found nothing due, from a millisecond to
/// a minute.
///
/// On shutdown the worker starts no new poll or item, waits up to 8 s for
/// what is under way and then kills it; unfinished work stays pending.
pub fn supervised(
  store: Store(Postgres),
  poll poll: Duration,
) -> supervision.ChildSpecification(Nil) {
  let poll_ms = moment.milliseconds(poll)
  let store = engine.working(store)
  supervision.worker(fn() {
    use Nil <- result.try(runnable(store, poll_ms))
    // The worker makes its loops itself, from the one store that it keeps.
    let work = fn() {
      let lost = fn() { engine.report(store, telemetry.PageLost) }
      // A page has so many lanes. So each receiver has a loop of its own, and
      // one that is away or slow for all its instances holds nothing else back.
      let ticking = fn(queue) {
        fn(errors, halted, woken) {
          turn(queue, lost, errors, poll_ms, Signs(halted, woken))
        }
      }
      let #(own, others) = engine.loops(store)
      #(lost, list.map(own, ticking), list.map(others, ticking))
    }
    use started <- result.map(start_worker(0, work))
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

@external(erlang, "shire_poller", "stop")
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
///
/// `one_at_a_time_by` gives each command a name. A worker calls the receiver for
/// items of one name one after the other, the oldest first, and for up to 16
/// names side by side:
///
///     runtime.connect(
///       store,
///       app.pay,
///       one_at_a_time_by: fn(payment) { payment.account },
///       to: receiver,
///     )
///
/// `fn(_) { "" }` gives all items one name, for a system that takes one call at a
/// time. Then a call of a second allows one item a second, and one that hangs
/// holds up the whole outlet. The worker of another node has names of its own,
/// and an item that waits after a failure is overtaken, as in `supervised`. The
/// function is pure: it runs at each attempt, and an exception in it counts as
/// one of the receiver, which is then not called.
pub fn connect(
  store: Store(Postgres),
  outlet: workflow.Outlet(c),
  one_at_a_time_by name: fn(c) -> String,
  to receiver: fn(String, c, Timestamp) -> Result(Nil, error.Declined),
) -> Result(Store(Postgres), Fault) {
  engine.connect(store, outlet, name, receiver)
}

/// Serve one of `store`'s outlets by a link to the context in `to`, instead of
/// a receiver written by hand, or subscribe that context to one of its events
/// (`event.subscribe`). While the other context is busy, unreachable or
/// being released, the item waits and is tried again; any other fault there
/// counts towards quarantine. The two may share a database and a pool: a
/// delivery holds no connection while it waits for the other side.
///
/// The first link of an outlet writes to the database of `store` where it goes
/// and whether it wants an answer. Another one is `Invalid` from then on, in
/// every process: declare a new outlet for it.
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
    /// not, requests that still owe their answer or have not had one (see
    /// `unanswered`), and replies that nobody has taken. By ID, as in `audit_delivery`.
    waiting: List(String),
    /// Workflows with a command that `about` could not read. Something about
    /// the person may be in it.
    unread: List(String),
  )
}

/// Erase what Shire keeps of the turns and messages that `about` picks. It is
/// given the name of a workflow, outlet or event, a command, and the time of its turn
/// or when it is due, and answers whether to erase it, or `Error(Nil)` if it
/// cannot tell. So it can pick a person, and also an age.
///
/// Of a receipt, a digest of its ID and the time it was written are left. The
/// message does not run again: whoever sends it hears `Error(Erased)`,
/// whatever its command. The command, the outcome, the trace, the instance's
/// key and what it owed are gone.
///
/// Settle outstanding exchanges while the needed application rows exist.
/// Delete application rows before erasing event records. Each pass waits
/// for open `event.import_past` pages so their copies can be found. The wait
/// needs `UPDATE` on `shire_links` and can return `Busy`.
///
/// Repeat until `Erasure(0, [], [])`. This covers matching runtime records.
/// Check application rows again after the last delivery. A late reply can
/// recreate them. Passes can be interrupted or run alongside other turns,
/// workers and erasure passes.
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
/// else in Shire forgets an ID.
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
