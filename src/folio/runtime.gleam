//// Use immutable snapshots in tests and the same submit contract on PostgreSQL.

import folio
import folio/context
import folio/data
import folio/error.{type Fault}
import folio/internal/sql
import folio/workflow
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

pub type Store(mode) =
  folio.Store(mode)

/// A memory store, for tests and simulation. Its clock starts at 0 and
/// moves only forward, with `at`.
pub fn memory(definition: context.Definition) -> Store(folio.Memory) {
  folio.memory(definition)
}

/// Move a memory store's clock to `now`. An earlier time than its clock is
/// `Invalid("time")`. A PostgreSQL store has no settable clock: the database
/// stamps each turn with its own time, in Unix milliseconds.
pub fn at(
  store: Store(folio.Memory),
  now: Int,
) -> Result(Store(folio.Memory), Fault) {
  folio.set_time(store, now)
}

/// The turn's time is the store's: a memory store's clock, or the database
/// clock read in the turn's own transaction.
pub fn submit(
  store: Store(m),
  id: String,
  address: workflow.Address(c, a, r),
  command: c,
) -> Result(#(Store(m), folio.Outcome(a, r)), Fault) {
  folio.submit(store, id, address, command)
}

pub fn inspect(store: Store(m), read: data.Read(a)) -> Result(a, Fault) {
  folio.inspect(store, read)
}

/// Work due by the store's time, oldest first.
pub fn ready(store: Store(m), limit: Int) -> Result(List(folio.Ticket), Fault) {
  folio.ready(store, limit)
}

/// Returns the store and what the delivery recorded: the destination and
/// its outcome, with the answer or refusal as encoded text. A redelivery of
/// a committed ticket returns the outcome recorded first.
pub fn deliver(
  store: Store(m),
  ticket: folio.Ticket,
) -> Result(#(Store(m), folio.Delivered), Fault) {
  folio.deliver(store, ticket)
}

/// The recorded turn that consumed a work item, by its work ID. An audit is
/// sensitive application data, including the originally read values.
pub fn audit_delivery(
  store: Store(m),
  id: String,
) -> Result(Option(folio.Audit), Fault) {
  folio.audit_delivery(store, id)
}

/// Run during deployment under the schema owner. Applies compatible
/// additions under the context migration lock, including engine upgrades.
pub fn migrate(
  definition: context.Definition,
  pool: process.Name(pog.Message),
) -> Result(Nil, Fault) {
  folio.migrate(definition, pool)
}

/// Check contracts and live schema, then open without DDL privileges.
pub fn open(
  definition: context.Definition,
  pool: process.Name(pog.Message),
) -> Result(Store(folio.Postgres), Fault) {
  folio.open(definition, pool)
}

pub type Backlog {
  Backlog(pending: Int, due: Int, paused: Int, oldest_due: Option(Int))
}

pub type Quarantined {
  Quarantined(
    id: String,
    destination: String,
    due: Int,
    failures: Int,
    reason: String,
  )
}

/// Operational counts exclude message payloads. Pending includes paused
/// and future work. Due counts only items eligible for delivery now.
pub fn backlog(store: Store(folio.Postgres)) -> Result(Backlog, Fault) {
  use tx <- folio.database(store)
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
  list.first(rows) |> result.replace_error(error.Storage("backlog"))
}

pub fn quarantined(
  store: Store(folio.Postgres),
  limit: Int,
) -> Result(List(Quarantined), Fault) {
  case limit >= 1 && limit <= 1000 {
    False -> Error(error.Invalid("limit"))
    True -> {
      use tx <- folio.database(store)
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
pub fn resume(store: Store(folio.Postgres), id: String) -> Result(Nil, Fault) {
  use tx <- folio.database(store)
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
  folio.now(store)
}

// Postpone an item after a transient fault without counting it towards
// quarantine. The delay grows with how late the item already is, so repeated
// transient faults back off geometrically without a stored attempt count.
fn defer(
  store: Store(folio.Postgres),
  ticket: folio.Ticket,
  now: Int,
) -> Result(Nil, Fault) {
  use tx <- folio.database(store)
  sql.exec(
    tx,
    "UPDATE folio_pending SET
      available=$2::bigint+least(greatest(($2::bigint-due)/4,100),10000)
      WHERE id=$1 AND NOT paused AND available <= $2",
    [pog.text(folio.work_id(ticket)), pog.int(now)],
  )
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
  store: Store(folio.Postgres),
  ticket: folio.Ticket,
  now: Int,
  reason: String,
) -> Result(Nil, Fault) {
  use tx <- folio.database(store)
  // Count an observed failure once even if two replicas raced the same ID.
  // Renewing a deadline changes its ID and cannot inherit this failure.
  sql.exec(
    tx,
    "UPDATE folio_pending SET failures=failures+1,paused=failures>=2,
      available=$2::bigint+100*(1 << least(failures,6)),reason=$3
      WHERE id=$1 AND NOT paused AND available <= $2",
    [pog.text(folio.work_id(ticket)), pog.int(now), pog.text(reason)],
  )
  |> result.replace(Nil)
}

@external(erlang, "folio_poller", "safe_delivery")
fn safe_delivery(work: fn() -> Result(a, Fault)) -> Result(a, Fault)

@external(erlang, "folio_poller", "safe_observe")
fn safe_observe(observe: fn(Event) -> Nil, event: Event) -> Nil

@external(erlang, "folio_poller", "protect")
fn protect(work: fn() -> a) -> Result(a, Nil)

pub type Event {
  /// A delivery committed, or had committed before, with this outcome.
  Processed(
    id: String,
    machine: String,
    late_ms: Int,
    outcome: folio.Outcome(String, String),
  )
  Delayed(id: String, machine: String, fault: Fault)
  Unavailable(Fault)
}

// Returned by an attempt whose item was deferred: its lane stops, the worker
// does not wait.
const deferred = -1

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
    cursor: Option(folio.Ticket),
    batch: List(#(Int, folio.Ticket)),
    pass: Int,
    errors: Int,
  )
}

const fresh = Poll(None, [], 0, 0)

fn step(
  store: Store(folio.Postgres),
  poll: Poll,
  idle: Int,
  observe: fn(Event) -> Nil,
) -> Result(#(Poll, Int), Fault) {
  case poll.batch {
    [_, ..] as page -> {
      use delay <- result.map(deliver_page(store, page, idle, observe))
      #(Poll(..poll, batch: [], pass: poll.pass + list.length(page)), delay)
    }
    [] -> {
      let revisit = poll.pass >= pass_limit
      let cursor = case revisit {
        True -> None
        False -> poll.cursor
      }
      use tickets <- result.map(folio.poll(store, batch_size, cursor))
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
// stops at a transient fault, so an instance never sees a later item
// before an earlier one that is still retrying. The page completes before
// the next poll, so stopping the worker drains in-flight turns.
fn deliver_page(
  store: Store(folio.Postgres),
  page: List(#(Int, folio.Ticket)),
  idle: Int,
  observe: fn(Event) -> Nil,
) -> Result(Int, Fault) {
  let replies =
    lanes(store, page)
    |> list.map(fn(lane) {
      let reply = process.new_subject()
      process.spawn(fn() {
        let outcome = case
          protect(fn() { run_lane(store, lane, idle, observe) })
        {
          Ok(outcome) -> outcome
          Error(Nil) -> Error(error.Storage("delivery lane"))
        }
        process.send(reply, outcome)
      })
      reply
    })
  list.try_fold(replies, 0, fn(delay, reply) {
    use lane_delay <- result.map(process.receive_forever(reply))
    int.max(delay, lane_delay)
  })
}

fn run_lane(
  store: Store(folio.Postgres),
  lane: List(#(Int, folio.Ticket)),
  idle: Int,
  observe: fn(Event) -> Nil,
) -> Result(Int, Fault) {
  case lane {
    [] -> Ok(0)
    [#(t, ticket), ..rest] -> {
      use delay <- result.try(attempt(store, ticket, t, idle, observe))
      case delay {
        0 -> run_lane(store, rest, idle, observe)
        _ if delay == deferred -> Ok(0)
        _ -> Ok(delay)
      }
    }
  }
}

fn lanes(
  store: Store(folio.Postgres),
  page: List(#(Int, folio.Ticket)),
) -> List(List(#(Int, folio.Ticket))) {
  let #(order, grouped) =
    list.fold(page, #([], dict.new()), fn(acc, item) {
      let #(order, grouped) = acc
      let key = folio.instance_of(store, item.1)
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

fn attempt(
  store: Store(folio.Postgres),
  ticket: folio.Ticket,
  t: Int,
  idle: Int,
  observe: fn(Event) -> Nil,
) -> Result(Int, Fault) {
  let id = folio.work_id(ticket)
  let machine = folio.destination(ticket)
  case safe_delivery(fn() { folio.deliver(store, ticket) }) {
    Ok(#(_, delivered)) -> {
      let late = t - folio.due_at(ticket)
      safe_observe(observe, Processed(id, machine, late, delivered.outcome))
      Ok(0)
    }
    Error(error.Obsolete) -> Ok(0)
    Error(fault) -> {
      safe_observe(observe, Delayed(id, machine, fault))
      case fault {
        error.SchemaChanged -> Error(fault)
        error.Busy | error.Conflict | error.Uncertain ->
          postpone(store, ticket, t, idle)
        error.Storage(code) ->
          case transient(code) {
            True -> postpone(store, ticket, t, idle)
            False ->
              result.replace(failed(store, ticket, t, "storage " <> code), 0)
          }
        _ -> {
          let kind = case fault {
            error.Corrupt(_) -> "corrupt"
            error.CallbackFailed -> "callback"
            error.MissingGuard(_) -> "guard"
            error.Mismatch(_) -> "contract"
            _ -> "invalid"
          }
          // Back off, then pause the item, so later work keeps flowing.
          result.replace(failed(store, ticket, t, kind), 0)
        }
      }
    }
  }
}

// A deferred item stops its lane without slowing the worker. If the deferral
// itself fails, the worker waits a poll interval before trying again.
fn postpone(
  store: Store(folio.Postgres),
  ticket: folio.Ticket,
  t: Int,
  idle: Int,
) -> Result(Int, Fault) {
  case defer(store, ticket, t) {
    Ok(Nil) -> Ok(deferred)
    Error(_) -> Ok(idle)
  }
}

fn turn(
  store: Store(folio.Postgres),
  poll: Poll,
  poll_ms: Int,
  observe: fn(Event) -> Nil,
) -> #(Poll, Int) {
  let outcome = case protect(fn() { step(store, poll, poll_ms, observe) }) {
    Ok(outcome) -> outcome
    Error(Nil) -> Error(error.Storage("poller"))
  }
  case outcome {
    Ok(#(next, delay)) -> #(Poll(..next, errors: 0), delay)
    Error(fault) -> {
      safe_observe(observe, Unavailable(fault))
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
  tick: fn(Poll) -> #(Poll, Int),
) -> actor.StartResult(Nil)

/// Install this child under an existing OTP supervisor after the pool.
/// Each poll delivers its page in concurrent lanes, one per workflow
/// instance; within a page an instance sees its items one at a time in due
/// order. Transient faults postpone an item without counting it; other
/// faults count towards quarantine.
/// Observer exceptions are contained and ignored, but keep the observer
/// fast and safe to call from several lanes at once.
pub fn supervised(
  store: Store(folio.Postgres),
  poll_ms: Int,
  observe: fn(Event) -> Nil,
) -> supervision.ChildSpecification(Nil) {
  supervision.worker(fn() {
    case folio.connected(store) && poll_ms >= 1 && poll_ms <= 60_000 {
      False ->
        Error(actor.InitFailed(
          "connect all outlets and set poll_ms between 1 and 60000",
        ))
      True ->
        start_worker(fresh, fn(poll) { turn(store, poll, poll_ms, observe) })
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
  store: Store(folio.Postgres),
  poll_ms: Int,
) -> actor.StartResult(Runner) {
  use _ <- result.try(
    case folio.connected(store) && poll_ms >= 1 && poll_ms <= 60_000 {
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

pub fn stop(started: actor.Started(Runner)) -> Result(Nil, Fault) {
  stop_supervisor(started.data.supervisor)
}

/// The callback runs outside the database transaction. It must deduplicate
/// by the supplied stable ID. Return Ok only after durable acknowledgement.
/// A crash between acknowledgement and local commit can cause another call.
/// Return Busy or Uncertain to be called again later, with a growing delay
/// and without counting towards quarantine; any other fault is counted.
pub fn connect(
  store: Store(folio.Postgres),
  outlet: folio.Outlet(c),
  sink: fn(String, c, Int) -> Result(Nil, Fault),
) -> Result(Store(folio.Postgres), Fault) {
  folio.connect(store, outlet, sink)
}

/// Administrative operation. Remove full read/write traces in a bounded
/// batch, retaining the envelope, outcome and original ID for deduplication.
/// Use the database insertion time, never a caller-supplied logical tick.
pub fn prune_traces(
  store: Store(folio.Postgres),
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
      use tx <- folio.database(store)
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
