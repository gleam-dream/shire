//// Use immutable snapshots in tests and the same submit contract on PostgreSQL.

import folio
import folio/context
import folio/data
import folio/error.{type Fault}
import folio/internal/sql
import folio/workflow
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import pog

pub type Store(mode) =
  folio.Store(mode)

pub fn memory(definition: context.Definition) -> Store(folio.Memory) {
  folio.memory(definition)
}

pub fn submit(
  store: Store(m),
  id: String,
  now: Int,
  address: workflow.Address(c, a, r),
  command: c,
) -> Result(#(Store(m), folio.Outcome(a, r)), Fault) {
  folio.submit(store, id, now, address, command)
}

pub fn inspect(store: Store(m), read: data.Read(a)) -> Result(a, Fault) {
  folio.inspect(store, read)
}

pub fn ready(
  store: Store(m),
  now: Int,
  limit: Int,
) -> Result(List(folio.Ticket), Fault) {
  folio.ready(store, now, limit)
}

pub fn deliver(
  store: Store(m),
  ticket: folio.Ticket,
  now: Int,
) -> Result(Store(m), Fault) {
  folio.deliver(store, ticket, now)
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

/// The production clock is database Unix time in milliseconds.
pub fn now(store: Store(folio.Postgres)) -> Result(Int, Fault) {
  use tx <- folio.database(store)
  use rows <- result.try(sql.query(
    tx,
    "SELECT floor(extract(epoch FROM clock_timestamp())*1000)::bigint",
    [],
    d.at([0], d.int),
  ))
  list.first(rows) |> result.replace_error(error.Storage("clock"))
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

pub type Event {
  Processed(id: String, machine: String, late_ms: Int)
  Delayed(id: String, machine: String, fault: Fault)
  Unavailable(Fault)
}

fn step(
  store: Store(folio.Postgres),
  cursor: Option(folio.Ticket),
  idle: Int,
  observe: fn(Event) -> Nil,
) -> Result(#(Option(folio.Ticket), Int), Fault) {
  use t <- result.try(now(store))
  use tickets <- result.try(folio.page(store, t, 1, cursor))
  case tickets {
    [] -> Ok(#(None, idle))
    [ticket, ..] -> {
      let id = folio.work_id(ticket)
      let machine = folio.destination(ticket)
      let delay = case safe_delivery(fn() { folio.deliver(store, ticket, t) }) {
        Ok(_) -> {
          observe(Processed(id, machine, t - folio.due_at(ticket)))
          Ok(0)
        }
        Error(error.Obsolete) -> Ok(0)
        Error(fault) -> {
          observe(Delayed(id, machine, fault))
          case fault {
            error.Busy | error.Conflict | error.Uncertain | error.Storage(_) ->
              Ok(idle)
            _ -> {
              let kind = case fault {
                error.Corrupt(_) -> "corrupt"
                error.CallbackFailed -> "callback"
                error.MissingGuard(_) -> "guard"
                error.Mismatch(_) -> "contract"
                _ -> "invalid"
              }
              use _ <- result.map(failed(store, ticket, t, kind))
              0
            }
          }
        }
      }
      result.map(delay, fn(ms) { #(Some(ticket), ms) })
    }
  }
}

@external(erlang, "folio_poller", "start")
fn start_worker(
  tick: fn(Option(folio.Ticket)) -> #(Option(folio.Ticket), Int),
) -> actor.StartResult(Nil)

/// Install this child under an existing OTP supervisor after the pool.
/// Keep the observer fast and non-throwing. Each worker owns one turn at a time.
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
        start_worker(fn(cursor) {
          case step(store, cursor, poll_ms, observe) {
            Ok(next) -> next
            Error(fault) -> {
              observe(Unavailable(fault))
              #(None, poll_ms)
            }
          }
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
