//// Use immutable snapshots in tests and the same submit contract on PostgreSQL.

import folio/context
import folio/data
import folio/error.{type Fault}
import folio/internal/engine
import folio/internal/protocol as p
import folio/internal/sql
import folio/port.{type Memory, type Postgres}
import folio/workflow
import gleam/bool
import gleam/dict
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import pog

/// A store, in memory or on PostgreSQL. Both run the same turns.
pub type Store(mode) =
  engine.Store(mode)

/// What a submitted command, or a delivered one, came to.
pub type Outcome(answer, refusal) {
  Accepted(answer)
  Owed
  Refused(refusal)
  /// A write named a parent row that does not exist. The domain edits and
  /// effects were discarded, the incoming work was consumed and the receipt
  /// records the table.
  ReferenceViolation(table: String)
  /// A context invariant failed on the turn's post-write image. Like a
  /// broken reference, the domain edits and effects were discarded, the
  /// incoming work was consumed and the receipt records the name.
  InvariantViolation(invariant: String)
}

/// What a turn recorded: the workflow that took it and its outcome. Each
/// workflow has its own answer and refusal types, so they are its encoded
/// text. An outlet's delivery is `Accepted("")` once its receiver
/// acknowledged it.
pub type Recorded {
  Recorded(workflow: String, outcome: Outcome(String, String))
}

/// Due work, as `ready` returns it. A ticket is tied to the open store that
/// returned it.
pub type Ticket =
  engine.Ticket

/// When the work is due, in the store's clock.
pub fn due(ticket: Ticket) -> Int {
  engine.due(ticket)
}

/// The name of the workflow the work is addressed to.
pub fn workflow(ticket: Ticket) -> String {
  engine.destination(ticket)
}

/// The work's ID: `audit_delivery` finds the turn that consumed it.
pub fn id(ticket: Ticket) -> String {
  engine.work_id(ticket)
}

/// A memory store, for tests and simulation. `db` is the value its ports
/// load from and save to; a definition whose workflows are all mapped takes
/// `Nil`. Its clock starts at 0 and moves only forward, with `at`.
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

/// The same store, checking its ports: after each `save` the turn loads
/// again and faults with `Port` unless the state is the evolved one. Wrap
/// the store in every test that runs a port, on both backends; not in
/// production, where it doubles the reads. It does not see a fact that
/// `load` missed or read wrongly, a mistake that `load` and `save` share, a
/// write to a table `load` does not read, or a race.
pub fn checked(store: Store(m)) -> Store(m) {
  engine.check_saves(store)
}

/// Move a memory store's clock to `now`. An earlier time than its clock is
/// `Invalid("time")`. A PostgreSQL store has no settable clock: the database
/// stamps each turn with its own time, in Unix milliseconds.
pub fn at(
  store: Store(Memory(db)),
  now: Int,
) -> Result(Store(Memory(db)), Fault) {
  engine.set_time(store, now)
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
  use outcome <- result.map(case saved.reply {
    p.Yes(v) ->
      result.map(engine.decode(engine.answer_codec(address), v), Accepted)
    p.No(v) ->
      result.map(engine.decode(engine.refusal_codec(address), v), Refused)
    p.Later -> Ok(Owed)
    p.BrokenReference(table) -> Ok(ReferenceViolation(table))
    p.Breached(name) -> Ok(InvariantViolation(name))
  })
  #(next, outcome)
}

fn recorded(saved: p.Saved) -> Recorded {
  let outcome = case saved.reply {
    p.Yes(answer) -> Accepted(answer)
    p.Later -> Owed
    p.No(reason) -> Refused(reason)
    p.BrokenReference(table) -> ReferenceViolation(table)
    p.Breached(name) -> InvariantViolation(name)
  }
  Recorded(saved.message.target, outcome)
}

/// Read a mapped workflow's tables. Temporary, as `folio/data` is: an
/// application queries its own tables, and `data` returns its memory value.
pub fn inspect(store: Store(m), read: data.Read(a)) -> Result(a, Fault) {
  engine.inspect(store, read)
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
  use #(next, saved) <- result.map(engine.deliver(store, ticket))
  #(next, recorded(saved))
}

/// A recorded turn. `command` is the command's encoded text. `trace` is the
/// revision a written port's turn ran at, with the state and facts it loaded
/// if the port is `recorded`; a mapped turn's holds the reads the decision
/// observed. An audit is sensitive application data, including the
/// originally read values.
pub type Audit {
  Audit(
    recorded: Recorded,
    identity: String,
    command: String,
    time: Int,
    trace: String,
  )
}

fn audited(saved: p.Saved) -> Audit {
  Audit(
    recorded(saved),
    saved.owner,
    saved.message.body,
    saved.time,
    saved.trace,
  )
}

/// The recorded turn of a submission, by its message ID.
pub fn audit(store: Store(m), id: String) -> Result(Option(Audit), Fault) {
  use saved <- result.map(engine.audit(store, id))
  option.map(saved, audited)
}

/// The recorded turn that consumed a work item, by its work ID (`id`
/// of a ticket, or the ID in a worker event or a quarantine listing). An ID
/// is enough because the turn outlives its ticket and the open store.
/// Submissions are audited with `audit`; their IDs find nothing here.
pub fn audit_delivery(
  store: Store(m),
  id: String,
) -> Result(Option(Audit), Fault) {
  use saved <- result.map(engine.audit_delivery(store, id))
  option.map(saved, audited)
}

/// How a recorded turn compares with the current rules. For a port that is
/// `recorded`, replay recomputes the decision from the recorded command,
/// time, state and facts, and compares its reply, its evolved state and its
/// effects with the record.
///
/// For a mapped workflow, replay recomputes
/// the decision from the recorded command, time and reads, compares its
/// reply and its proposed writes and effects with the record, and only then
/// lets the current invariants answer from the recorded post-write
/// observations. A refused turn's record keeps the proposal its refusal
/// discarded, so a changed decision never matches the recorded refusal.
/// Replay writes nothing, queues nothing and calls no receiver. A pruned
/// trace is `Error(TraceExpired)`; evidence that does not decode is
/// `Error(Corrupt("journal"))`.
pub type Replay {
  Reproduced
  Diverged
  /// The turn recorded `ReferenceViolation(table)`, and the current
  /// decision makes the same proposal on the recorded reads. This reports
  /// the recorded refusal: replay checks no foreign key against the current
  /// schema.
  ReferenceViolated(table: String)
  /// The turn's port was not `recorded`, or it ran at another revision or
  /// with other state and facts formats, where other rules may rightly
  /// decide differently, or before its workflow had a port.
  ///
  /// Or the turn was refused by a broken reference or a breached invariant,
  /// and its record does not keep the refused proposal in a version this
  /// release compares, as records written before it was kept do not. The
  /// current decision cannot be compared with it. Such a record still
  /// audits and deduplicates as before.
  InsufficientEvidence
  NotRecorded
}

fn replayed(replayed: engine.Replayed) -> Replay {
  case replayed {
    engine.Same -> Reproduced
    engine.Different -> Diverged
    engine.Broken(table) -> ReferenceViolated(table)
    engine.InsufficientEvidence -> InsufficientEvidence
    engine.Missing -> NotRecorded
  }
}

/// Compare the current rules with the recorded turn of a submission. No
/// live domain row is read, and no effects are delivered.
pub fn replay(store: Store(m), id: String) -> Result(Replay, Fault) {
  result.map(engine.replay(store, id), replayed)
}

/// Compare the current rules with the turn that consumed a ticket.
pub fn replay_delivery(
  store: Store(m),
  ticket: Ticket,
) -> Result(Replay, Fault) {
  result.map(engine.replay_delivery(store, ticket), replayed)
}

/// Install or extend a context whose workflows use table mappings, during
/// deployment, under the schema owner. Temporary, as the mappings are: a
/// context with written ports has its own migration files and never calls
/// this. It applies compatible additions under the context's migration lock,
/// including engine upgrades, and moves the installation to the definition's
/// `context.revision`, never back.
pub fn migrate(
  definition: context.Definition(mode),
  pool: process.Name(pog.Message),
) -> Result(Nil, Fault) {
  engine.migrate(definition, pool)
}

/// Open the context for a definition, under the application role: no DDL.
/// The database must be at the definition's `context.revision` and hold
/// Folio's tables as this engine knows them, or the answer is
/// `SchemaChanged`. The first `open` at a revision records the formats of its
/// commands, answers and refusals; a later one with other formats at the same
/// revision is refused, because the new number was forgotten. Pending work is
/// not read: ask `unreadable`.
pub fn open(
  definition: context.Definition(Postgres),
  pool: process.Name(pog.Message),
) -> Result(Store(Postgres), Fault) {
  engine.open(definition, pool)
}

/// The ID and workflow of each pending item that this definition's codecs
/// cannot read back exactly, or whose workflow it does not declare. The
/// definition needs no open store and the database may be at any revision:
/// ask the new code before a release and the old code before its down, and
/// again once the other nodes have stopped. A worker counts such an item as a
/// failure and pauses it, and `resume` releases it after a repair.
pub fn unreadable(
  definition: context.Definition(Postgres),
  pool: process.Name(pog.Message),
) -> Result(List(#(String, String)), Fault) {
  engine.unreadable(definition, pool)
}

pub type Backlog {
  Backlog(pending: Int, due: Int, paused: Int, oldest_due: Option(Int))
}

pub type Quarantined {
  Quarantined(
    id: String,
    workflow: String,
    due: Int,
    failures: Int,
    reason: String,
  )
}

/// Operational counts exclude message payloads. Pending includes paused
/// and future work. Due counts only items eligible for delivery now.
pub fn backlog(store: Store(Postgres)) -> Result(Backlog, Fault) {
  use tx <- engine.database(store)
  let decoder = {
    use pending <- d.field(0, d.int)
    use ready <- d.field(1, d.int)
    use paused <- d.field(2, d.int)
    use oldest <- d.field(3, d.optional(d.int))
    d.success(Backlog(pending, ready, paused, oldest))
  }
  use rows <- result.try(sql.query(
    tx,
    "
    SELECT count(*),count(*) FILTER (WHERE eligible),count(*) FILTER (WHERE paused),min(due) FILTER (WHERE eligible)
    FROM (SELECT paused,due, NOT paused AND greatest(available,due) <= floor(extract(epoch from statement_timestamp())*1000)::bigint AS eligible FROM folio_pending) p",
    [],
    decoder,
  ))
  list.first(rows) |> result.replace_error(error.Internal("backlog"))
}

pub fn quarantined(
  store: Store(Postgres),
  limit: Int,
) -> Result(List(Quarantined), Fault) {
  case limit >= 1 && limit <= 1000 {
    False -> Error(error.Invalid("limit"))
    True -> {
      use tx <- engine.database(store)
      let decoder = {
        use id <- d.field(0, d.string)
        use target <- d.field(1, d.string)
        use due <- d.field(2, d.int)
        use failures <- d.field(3, d.int)
        use reason <- d.field(4, d.string)
        d.success(Quarantined(id, target, due, failures, reason))
      }
      sql.query(
        tx,
        "SELECT id,machine,due,failures,reason FROM folio_pending WHERE paused ORDER BY due,id LIMIT $1",
        [pog.int(limit)],
        decoder,
      )
    }
  }
}

/// Repair the underlying problem before resuming the original ID.
pub fn resume(store: Store(Postgres), id: String) -> Result(Nil, Fault) {
  use tx <- engine.database(store)
  use count <- result.try(
    sql.exec(
      tx,
      "UPDATE folio_pending SET paused=false,available=0,failures=0,reason='' WHERE id=$1 AND paused",
      [pog.text(id)],
    ),
  )
  case count {
    1 -> Ok(Nil)
    _ -> Error(error.Obsolete)
  }
}

/// The store's time: a memory store's clock, or the database clock in Unix
/// milliseconds, the time PostgreSQL turns are stamped with.
pub fn now(store: Store(m)) -> Result(Int, Fault) {
  engine.now(store)
}

// The database clock when a failure is recorded. Retry delays count from
// it, not from the poll that fetched the item: a receiver or a turn may
// have taken longer than the delay itself.
const failed_at =
  "(SELECT floor(extract(epoch FROM clock_timestamp())*1000)::bigint AS tick) clock"

// Postpone an item after a transient fault without counting it towards
// quarantine. The delay grows with how late the item already is, so repeated
// transient faults back off geometrically without a stored attempt count.
// `fetched` is the poll's time: an item another worker has already
// postponed or counted since is available later than that, so it is left
// alone.
fn defer(
  store: Store(Postgres),
  ticket: Ticket,
  fetched: Int,
) -> Result(Nil, Fault) {
  use tx <- engine.database(store)
  sql.exec(tx, "UPDATE folio_pending SET
      available=tick+least(greatest((tick-due)/4,100),10000)
      FROM " <> failed_at <> "
      WHERE id=$1 AND NOT paused AND available <= $2", [
    pog.text(engine.work_id(ticket)),
    pog.int(fetched),
  ])
  |> result.replace(Nil)
}

// Storage errors that a later attempt can clear: lost connections (08),
// exhausted resources (53), shutdowns (57P), and conflicts that escaped the
// retry budget (40, 55P03). Anything else, such as a missing privilege or a
// statement timeout, repeats, so it is counted towards quarantine.
fn transient(code: String) -> Bool {
  string.starts_with(code, "08")
  || string.starts_with(code, "53")
  || string.starts_with(code, "57P")
  || string.starts_with(code, "40")
  || code == "55P03"
}

fn failed(
  store: Store(Postgres),
  ticket: Ticket,
  fetched: Int,
  reason: String,
) -> Result(Nil, Fault) {
  use tx <- engine.database(store)
  // Count an observed failure once even if two replicas raced the same ID:
  // the first to record it moves availability past the poll's time.
  // Renewing a deadline changes its ID and cannot inherit this failure.
  sql.exec(tx, "UPDATE folio_pending SET failures=failures+1,paused=failures>=2,
      available=tick+100*(1 << least(failures,6)),reason=$3
      FROM " <> failed_at <> "
      WHERE id=$1 AND NOT paused AND available <= $2", [
    pog.text(engine.work_id(ticket)),
    pog.int(fetched),
    pog.text(reason),
  ])
  |> result.replace(Nil)
}

@external(erlang, "folio_poller", "safe_delivery")
fn safe_delivery(work: fn() -> Result(a, Fault)) -> Result(a, Fault)

// What a page gets from its worker: where to send events, and whether the
// worker is stopping, in which case no new poll or item starts.
type Hooks {
  Hooks(emit: fn(Event) -> Nil, halted: fn() -> Bool)
}

@external(erlang, "folio_poller", "protect")
fn protect(work: fn() -> a) -> Result(a, Nil)

@external(erlang, "folio_poller", "join")
fn join(lanes: List(fn() -> a), died: a) -> List(a)

pub type Event {
  /// A delivery committed, or had committed before, with this outcome.
  /// `late_ms` is the delivering turn's database time minus the item's due
  /// time; for a redelivery, the turn that first consumed it.
  Processed(
    id: String,
    workflow: String,
    late_ms: Int,
    outcome: Outcome(String, String),
  )
  Delayed(id: String, workflow: String, fault: Fault)
  Unavailable(Fault)
  /// This many earlier events were dropped because the observer fell 256
  /// events behind.
  Dropped(events: Int)
}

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
  hooks: Hooks,
) -> Result(#(Poll, Int), Fault) {
  use <- bool.guard(hooks.halted(), Ok(#(poll, idle)))
  case poll.batch {
    [_, ..] as page -> {
      use delay <- result.map(deliver_page(store, page, idle, hooks))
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
  hooks: Hooks,
) -> Result(Int, Fault) {
  lanes(store, page)
  |> list.map(fn(lane) {
    fn() {
      case protect(fn() { run_lane(store, lane, idle, hooks) }) {
        Ok(outcome) -> outcome
        Error(Nil) -> Error(error.Internal("delivery lane"))
      }
    }
  })
  |> join(Error(error.Internal("delivery lane")))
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
  hooks: Hooks,
) -> Result(Int, Fault) {
  case lane, hooks.halted() {
    [], _ -> Ok(0)
    // A stopping worker starts no further item; the rest stays pending.
    _, True -> Ok(0)
    [#(t, ticket), ..rest], False -> {
      use next <- result.try(attempt(store, ticket, t, idle, hooks))
      case next {
        Continue -> run_lane(store, rest, idle, hooks)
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
  case protect(fn() { engine.instance_of(store, ticket) }) {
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
  // A later attempt can clear it: postpone without counting.
  Postpone
  // Count towards quarantine, with this reason.
  Count(reason: String)
}

fn handling(fault: Fault) -> Handling {
  case fault {
    error.Obsolete -> Skip
    error.SchemaChanged -> Halt
    // Contention is retried inside the attempt and surfaces as Busy.
    error.Busy | error.Uncertain -> Postpone
    error.Storage(code) ->
      case transient(code) {
        True -> Postpone
        False -> Count("storage " <> code)
      }
    error.Internal(reason) -> Count("storage " <> reason)
    // The receiver's own answer, never one of this context's faults.
    error.Unacknowledged(error.RetryLater(_)) -> Postpone
    error.Unacknowledged(error.Rejected(reason)) ->
      Count("rejected " <> string.slice(reason, 0, 200))
    error.Corrupt(_) -> Count("corrupt")
    error.CallbackFailed -> Count("callback")
    error.Port(reason) -> Count("port " <> string.slice(reason, 0, 200))
    error.MissingRow(_) -> Count("guard")
    error.Mismatch(_) -> Count("contract")
    error.Unbound(_)
    | error.TraceExpired
    | error.Constraint(_)
    | error.Invalid(_)
    | error.ReadLimit(..)
    | error.StaleWrite(_)
    | error.DuplicateWrite(_)
    | error.DuplicateSlot(_)
    | error.ReusedId
    | error.TooEarly -> Count("invalid")
  }
}

fn attempt(
  store: Store(Postgres),
  ticket: Ticket,
  t: Int,
  idle: Int,
  hooks: Hooks,
) -> Result(Next, Fault) {
  let id = engine.work_id(ticket)
  let workflow = engine.destination(ticket)
  case safe_delivery(fn() { engine.deliver(store, ticket) }) {
    Ok(#(_, saved)) -> {
      let late = saved.time - engine.due(ticket)
      let delivered = recorded(saved)
      hooks.emit(Processed(id, workflow, late, delivered.outcome))
      Ok(Continue)
    }
    Error(fault) ->
      case handling(fault) {
        Skip -> Ok(Continue)
        Halt -> {
          hooks.emit(Delayed(id, workflow, fault))
          Error(fault)
        }
        Postpone -> {
          hooks.emit(Delayed(id, workflow, fault))
          postpone(store, ticket, t, idle)
        }
        // Back off, then pause the item, so later work keeps flowing.
        Count(reason) -> {
          hooks.emit(Delayed(id, workflow, fault))
          result.replace(failed(store, ticket, t, reason), Stop(0))
        }
      }
  }
}

// A deferred item stops its lane without slowing the worker. If the deferral
// itself fails, the worker waits a poll interval before trying again.
fn postpone(
  store: Store(Postgres),
  ticket: Ticket,
  t: Int,
  idle: Int,
) -> Result(Next, Fault) {
  case defer(store, ticket, t) {
    Ok(Nil) -> Ok(Stop(0))
    Error(_) -> Ok(Stop(idle))
  }
}

fn turn(
  store: Store(Postgres),
  poll: Poll,
  poll_ms: Int,
  hooks: Hooks,
) -> #(Poll, Int) {
  let outcome = case protect(fn() { step(store, poll, poll_ms, hooks) }) {
    Ok(outcome) -> outcome
    Error(Nil) -> Error(error.Internal("poller"))
  }
  case outcome {
    Ok(#(next, delay)) -> #(Poll(..next, errors: 0), delay)
    Error(fault) -> {
      hooks.emit(Unavailable(fault))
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

@external(erlang, "folio_poller", "start")
fn start_worker(
  initial: Poll,
  observe: fn(Event) -> Nil,
  tick: fn(Poll, fn(Event) -> Nil, fn() -> Bool) -> #(Poll, Int),
) -> actor.StartResult(Nil)

/// Install this child under an existing OTP supervisor after the pool.
/// Each poll delivers its page in concurrent lanes, one per workflow
/// instance; within a page an instance sees its items one at a time in due
/// order, and a lane stops at its first fault. Transient faults postpone an
/// item without counting it; other faults count towards quarantine.
///
/// The observer runs in a process of its own, one event at a time, so it
/// never holds a delivery. Its exceptions are ignored. If 256 events are
/// waiting for it, further events are dropped and counted, and it gets
/// `Dropped(n)` before its next event. If its process is killed, a new one
/// takes over; the events that were queued for the old one are lost.
///
/// On shutdown the worker starts no new poll or item, waits up to 8 s for
/// the current page and then kills it; unfinished work stays pending.
pub fn supervised(
  store: Store(Postgres),
  poll_ms: Int,
  observe: fn(Event) -> Nil,
) -> supervision.ChildSpecification(Nil) {
  supervision.worker(fn() {
    case engine.connected(store) && poll_ms >= 1 && poll_ms <= 60_000 {
      False ->
        Error(actor.InitFailed(
          "connect all outlets and set poll_ms between 1 and 60000",
        ))
      True ->
        start_worker(fresh, observe, fn(poll, emit, halted) {
          turn(store, poll, poll_ms, Hooks(emit, halted))
        })
    }
  })
  |> supervision.timeout(10_000)
}

pub opaque type Runner {
  Runner(supervisor: process.Pid)
}

/// Start a linked supervisor for a single context. Use supervised for
/// multiple contexts or custom telemetry in your application's OTP tree.
pub fn start(
  store: Store(Postgres),
  poll_ms: Int,
) -> actor.StartResult(Runner) {
  use _ <- result.try(
    case engine.connected(store) && poll_ms >= 1 && poll_ms <= 60_000 {
      True -> Ok(Nil)
      False ->
        Error(actor.InitFailed(
          "connect all outlets and set poll_ms between 1 and 60000",
        ))
    },
  )
  use started <- result.map(
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(supervised(store, poll_ms, fn(_) { Nil }))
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
pub fn connect(
  store: Store(Postgres),
  outlet: workflow.Outlet(c),
  receiver: fn(String, c, Int) -> Result(Nil, error.Declined),
) -> Result(Store(Postgres), Fault) {
  engine.connect(store, outlet, receiver)
}

/// Administrative operation. Remove full read/write traces in a bounded
/// batch, retaining the envelope, outcome and original ID for deduplication.
/// A refused turn's kept proposal is part of its trace and goes with it.
/// Use the database insertion time, never a caller-supplied logical tick.
pub fn prune_traces(
  store: Store(Postgres),
  older_than_ms: Int,
  limit: Int,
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
      sql.exec(
        tx,
        "
        WITH batch AS (
          SELECT id FROM folio_journal
          WHERE trace::text <> 'null'
            AND recorded_at < statement_timestamp() - $1::bigint * interval '1 millisecond'
          ORDER BY recorded_at,id LIMIT $2 FOR UPDATE SKIP LOCKED
        )
        UPDATE folio_journal j SET trace='null'::json FROM batch WHERE j.id=batch.id",
        [pog.int(older_than_ms), pog.int(limit)],
      )
    }
  }
}
