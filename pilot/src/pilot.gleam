//// Command line for the case review pilot. See README.md for operation.
////
////   migrate                          apply this program's migrations (owner role)
////   rollback                         undo the last migration (owner role)
////   compare                          what differs between program and database
////   serve [seconds]                  supervised pool + delivery worker
////   submit <request-id> open <case> <sla_ms>
////   submit <request-id> extend <case> <extra_ms>
////   submit <request-id> resolve <case>
////   inspect [case]                   case state, backlog, quarantine
////   resume <id>                      deliver a quarantined item again
////   resume-all <reason>              the same for all with this reason
////   erase <case>                     remove a resolved case, and what Shire
////                                    keeps of it (owner role)
////   smoke [memory]                   self-check (memory, then PostgreSQL)

import cigogne
import cigogne/config as cigogne_config
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import gleam/time/duration
import pilot/casedesk.{type Desk}
import pilot/config.{type Settings}
import pilot/moment
import pilot/sql
import pog
import shire/error.{type Fault}
import shire/port
import shire/runtime
import shire/telemetry

@external(erlang, "pilot_ffi", "args")
fn args() -> List(String)

@external(erlang, "pilot_ffi", "halt")
fn halt(code: Int) -> Nil

@external(erlang, "pilot_ffi", "await_stop")
fn await_stop(ms: Int) -> String

@external(erlang, "pilot_ffi", "stop_supervisor")
fn stop_supervisor(pid: process.Pid) -> Result(Nil, Nil)

@external(erlang, "pilot_ffi", "unique")
fn unique() -> String

const usage =
  "usage: pilot migrate
       pilot rollback
       pilot compare
       pilot serve [seconds]
       pilot submit <request-id> open <case> <sla_ms>
       pilot submit <request-id> extend <case> <extra_ms>
       pilot submit <request-id> resolve <case>
       pilot inspect [case]
       pilot resume <id>
       pilot resume-all <reason>
       pilot erase <case>
       pilot smoke [memory]"

pub fn main() -> Nil {
  let outcome = case args() {
    ["migrate"] -> with_settings(migrate)
    ["rollback"] -> with_settings(rollback)
    ["compare"] -> with_settings(compare)
    ["serve"] -> with_settings(serve(_, 0))
    ["serve", secs] ->
      case int.parse(secs) {
        Ok(n) if n > 0 -> with_settings(serve(_, n * 1000))
        _ -> Error(usage)
      }
    ["submit", request, ..rest] -> with_settings(submit(_, request, rest))
    ["inspect"] -> with_settings(inspect(_, None))
    ["inspect", id] -> with_settings(inspect(_, Some(id)))
    ["resume", id] -> with_settings(resume(_, id))
    ["resume-all", reason] -> with_settings(resume_all(_, reason))
    ["erase", id] -> with_settings(erase(_, id))
    ["smoke", "memory"] -> memory_smoke()
    ["smoke"] -> {
      use _ <- result.try(memory_smoke())
      with_settings(postgres_smoke)
    }
    _ -> Error(usage)
  }
  case outcome {
    Ok(Nil) -> Nil
    Error(message) -> {
      io.println_error(message)
      halt(1)
    }
  }
}

fn with_settings(
  run: fn(Settings) -> Result(Nil, String),
) -> Result(Nil, String) {
  use settings <- result.try(config.load())
  run(settings)
}

fn fault(step: String) -> fn(Fault) -> String {
  fn(f) { step <> " failed: " <> string.inspect(f) }
}

fn connect(settings: Settings) -> Result(process.Name(pog.Message), String) {
  let name = process.new_name("pilot_pool")
  case pog.start(config.pool(settings, name)) {
    Ok(_) -> Ok(name)
    Error(_) -> Error("cannot start pool")
  }
}

type Opened {
  Opened(
    desk: Desk(port.Postgres),
    store: runtime.Store(port.Postgres),
    pool: process.Name(pog.Message),
  )
}

fn open(settings: Settings) -> Result(Opened, String) {
  use pool <- result.try(connect(settings))
  open_on(pool)
}

fn open_on(pool: process.Name(pog.Message)) -> Result(Opened, String) {
  use desk <- result.try(casedesk.app(casedesk.postgres()))
  case runtime.open(desk.definition, pool) {
    Ok(store) -> Ok(Opened(desk, store, pool))
    Error(f) -> Error(refused(f))
  }
}

/// Why the store did not open.
fn refused(f: Fault) -> String {
  case f {
    error.SchemaChanged ->
      "the schema casedesk is missing or at another release than this program; a newer program's `migrate`, run as the schema owner, brings it forward"
    _ -> fault("open")(f)
  }
}

/// Read outside any turn, and only while the schema is at this program's
/// release.
fn case_of(
  opened: Opened,
  id: String,
) -> Result(Option(casedesk.Case), String) {
  runtime.read(opened.store, casedesk.find(_, id))
  |> result.map_error(fault("read"))
}

// ---------------------------------------------------------------- migrate

/// Cigogne over the files in this program's own `priv/migrations`, which a
/// shipment carries.
fn migrations(
  pool: process.Name(pog.Message),
) -> Result(cigogne.MigrationEngine, String) {
  cigogne_config.Config(
    ..cigogne_config.default_config,
    database: cigogne_config.ConnectionDbConfig(pog.named_connection(pool)),
    migrations: cigogne_config.MigrationsConfig(
      ..cigogne_config.default_migrations_config,
      application_name: "pilot",
    ),
  )
  |> cigogne.create_engine
  |> migrating("reading the migrations")
}

fn migrating(
  result: Result(a, cigogne.CigogneError),
  step: String,
) -> Result(a, String) {
  use e <- result.map_error(result)
  cigogne.print_error(e)
  step <> " failed"
}

/// Each file is applied in its own transaction, which the driver ends after
/// five seconds. Opening the store then checks that the files and the code
/// are of one release.
fn migrate(settings: Settings) -> Result(Nil, String) {
  use pool <- result.try(connect(settings))
  use engine <- result.try(migrations(pool))
  use _ <- result.try(
    cigogne.get_unapplied_migrations(engine)
    |> list.try_each(fn(file) { cigogne.apply_migrations(engine, [file]) })
    |> migrating("migrate"),
  )
  use _ <- result.map(open_on(pool))
  io.println("migrated and verified " <> config.describe(settings))
}

fn rollback(settings: Settings) -> Result(Nil, String) {
  use pool <- result.try(connect(settings))
  use engine <- result.try(migrations(pool))
  use _ <- result.map(cigogne.rollback(engine) |> migrating("rollback"))
  io.println("rolled back one migration " <> config.describe(settings))
}

/// Works at any release of the schema and writes nothing: run the new
/// program's before `migrate`, and the old program's before `rollback`. The
/// other release is what they are asked about, so it alone is no failure.
fn compare(settings: Settings) -> Result(Nil, String) {
  use pool <- result.try(connect(settings))
  use desk <- result.try(casedesk.app(casedesk.postgres()))
  use found <- result.try(
    runtime.compare(desk.definition, pool, turns: 1000)
    |> result.map_error(fault("compare")),
  )
  list.each(found.differences, fn(difference) {
    io.println("differs " <> string.inspect(difference))
  })
  io.println("decided " <> int.to_string(found.decided) <> " turns again")
  case
    list.all(found.differences, fn(difference) {
      case difference {
        runtime.Revision(_) -> True
        _ -> False
      }
    })
  {
    True -> Ok(Nil)
    False -> Error("this program cannot take over from the one that serves")
  }
}

// ------------------------------------------------------------------ serve

fn observe(event: telemetry.Event) -> Nil {
  case event {
    telemetry.Called(call: telemetry.Deliver(workflow, work, late), ending:, ..) -> {
      let about = "id=" <> work <> " to=" <> workflow
      let late = case late {
        Some(late) ->
          " late_ms=" <> int.to_string(duration.to_milliseconds(late))
        None -> ""
      }
      case ending {
        telemetry.Accepted
        | telemetry.Owed
        | telemetry.Refused
        | telemetry.Repeated ->
          io.println(
            "delivered "
            <> about
            <> late
            <> " ending="
            <> string.inspect(ending),
          )
        // It was replaced or cancelled after the worker had read it.
        telemetry.Failed("obsolete") -> Nil
        _ ->
          io.println_error(
            "delayed " <> about <> late <> " fault=" <> string.inspect(ending),
          )
      }
    }
    telemetry.Called(ending: telemetry.Done, ..) -> Nil
    telemetry.Called(ending:, ..) ->
      io.println_error("store unavailable fault=" <> string.inspect(ending))
    telemetry.Quarantined(workflow:, work:, fault:, ..) ->
      io.println_error(
        "paused id=" <> work <> " to=" <> workflow <> " fault=" <> fault,
      )
    telemetry.Unheard(event:, work:, ..) ->
      io.println("unheard event=" <> event <> " id=" <> work)
    telemetry.WorkerStarted(_) -> io.println("worker started")
    telemetry.PageLost(_) -> io.println_error("a page of deliveries was lost")
    telemetry.Dropped(n) ->
      io.println_error("dropped events=" <> int.to_string(n))
  }
}

/// The observer, the pool, then the delivery worker (rest-for-one: a pool
/// restart also restarts the worker, which re-opens and re-validates the
/// store).
pub fn start_tree(
  settings: Settings,
) -> Result(actor.Started(supervisor.Supervisor), String) {
  let name = process.new_name("pilot_serve_pool")
  let observer = process.new_name("pilot_observer")
  use desk <- result.try(casedesk.app(casedesk.postgres()))
  let worker =
    supervision.worker(fn() {
      case runtime.open(desk.definition, name) {
        Ok(store) ->
          runtime.supervised(
            runtime.observed(store, by: observer),
            duration.milliseconds(settings.poll_ms),
          ).start()
        Error(f) -> Error(actor.InitFailed(refused(f)))
      }
    })
    |> supervision.timeout(10_000)
  supervisor.new(supervisor.RestForOne)
  |> supervisor.restart_tolerance(intensity: 5, period: 30)
  |> supervisor.add(telemetry.observer(observer, observe))
  |> supervisor.add(pog.supervised(config.pool(settings, name)))
  |> supervisor.add(worker)
  |> supervisor.start
  |> result.replace_error("cannot start service")
}

fn serve(settings: Settings, ms: Int) -> Result(Nil, String) {
  use started <- result.try(start_tree(settings))
  io.println(
    "serving "
    <> config.describe(settings)
    <> " poll_ms="
    <> int.to_string(settings.poll_ms),
  )
  let why = await_stop(ms)
  io.println("stopping (" <> why <> "), draining in-flight turn")
  case stop_supervisor(started.pid) {
    Ok(Nil) -> {
      io.println("stopped")
      Ok(Nil)
    }
    Error(Nil) -> Error("shutdown timed out")
  }
}

// ----------------------------------------------------------------- submit

fn parse_ms(raw: String) -> Result(Int, String) {
  int.parse(raw) |> result.replace_error("not an integer: " <> raw)
}

fn show(
  outcome: runtime.Outcome(a, casedesk.Rejection),
  answer: fn(a) -> String,
) {
  case outcome {
    runtime.Accepted(a) -> "accepted" <> answer(a)
    runtime.Owed -> "owed"
    runtime.Refused(r) -> "refused " <> casedesk.rejection_name(r)
  }
}

fn reply(r: casedesk.Reply) -> String {
  case r {
    casedesk.Scheduled(ms) -> " due_ms=" <> int.to_string(ms)
    casedesk.ClosedCase -> ""
  }
}

fn submit(settings: Settings, request: String, rest: List(String)) {
  use Opened(desk:, store:, ..) <- result.try(open(settings))
  let sent = case rest {
    ["open", id, sla] -> {
      use sla <- result.try(parse_ms(sla))
      runtime.submit(store, request, desk.manage, casedesk.OpenCase(id, sla))
      |> result.map(fn(r) { show(r.1, reply) })
      |> result.map_error(fault("submit"))
    }
    ["extend", id, extra] -> {
      use extra <- result.try(parse_ms(extra))
      runtime.submit(store, request, desk.manage, casedesk.Extend(id, extra))
      |> result.map(fn(r) { show(r.1, reply) })
      |> result.map_error(fault("submit"))
    }
    ["resolve", id] ->
      runtime.submit(store, request, desk.manage, casedesk.Resolve(id))
      |> result.map(fn(r) { show(r.1, reply) })
      |> result.map_error(fault("submit"))
    _ -> Error(usage)
  }
  use line <- result.map(sent)
  io.println(line <> " request=" <> request)
}

// ---------------------------------------------------------------- inspect

fn inspect(settings: Settings, id: Option(String)) -> Result(Nil, String) {
  use opened <- result.try(open(settings))
  let store = opened.store
  use _ <- result.try(case id {
    None -> Ok(Nil)
    Some(id) -> {
      use found <- result.map(case_of(opened, id))
      io.println(case found {
        Some(c) -> "case " <> id <> " " <> casedesk.describe(c)
        None -> "case " <> id <> " not found"
      })
    }
  })
  use b <- result.try(
    runtime.backlog(store) |> result.map_error(fault("backlog")),
  )
  io.println(
    "backlog pending="
    <> int.to_string(b.pending)
    <> " due="
    <> int.to_string(b.due)
    <> " quarantined="
    <> int.to_string(b.paused)
    <> " oldest_due_ms="
    <> option.map(b.oldest_due, fn(due) { int.to_string(moment.unix(due)) })
    |> option.unwrap("-"),
  )
  use q <- result.map(
    runtime.quarantined(store, 20) |> result.map_error(fault("quarantined")),
  )
  list.each(q, fn(item) {
    io.println(
      "quarantined id="
      <> item.id
      <> " to="
      <> item.workflow
      <> " failures="
      <> int.to_string(item.failures)
      <> " reason="
      <> item.reason,
    )
  })
}

// ----------------------------------------------------------------- repair

/// After the cause is repaired. A running `serve` takes the item at once.
fn resume(settings: Settings, id: String) -> Result(Nil, String) {
  use Opened(store:, ..) <- result.try(open(settings))
  case runtime.resume(store, id) {
    Ok(Nil) -> Ok(io.println("resumed id=" <> id))
    Error(error.Obsolete) -> Error("no item is paused under this id")
    Error(f) -> Error(fault("resume")(f))
  }
}

/// The reason as `inspect` prints it.
fn resume_all(settings: Settings, reason: String) -> Result(Nil, String) {
  use Opened(store:, ..) <- result.try(open(settings))
  runtime.resume_all(store, paused_for: reason)
  |> result.map(fn(n) { io.println("resumed items=" <> int.to_string(n)) })
  |> result.map_error(fault("resume-all"))
}

/// The case's own row first, then what Shire keeps of it. It may be run again
/// after any failure.
fn erase(settings: Settings, id: String) -> Result(Nil, String) {
  use opened <- result.try(open(settings))
  use found <- result.try(case_of(opened, id))
  use _ <- result.try(case found {
    None | Some(casedesk.Case(status: casedesk.Resolved, ..)) -> Ok(Nil)
    Some(_) -> Error("the case is not resolved: resolve it first")
  })
  use _ <- result.try(
    sql.remove_case(pog.named_connection(opened.pool), id)
    |> result.map_error(fn(e) { "remove failed: " <> string.inspect(e) }),
  )
  use erased <- result.map(erased(opened.store, id, 0))
  io.println("erased receipts=" <> int.to_string(erased))
}

/// Until nothing is found.
fn erased(
  store: runtime.Store(port.Postgres),
  id: String,
  before: Int,
) -> Result(Int, String) {
  case runtime.erase(store, casedesk.about(id)) {
    Ok(runtime.Erasure(0, [], [])) -> Ok(before)
    Ok(runtime.Erasure(erased: n, waiting: [], unread: [])) ->
      erased(store, id, before + n)
    Ok(left) ->
      Error(
        "not finished: waiting="
        <> string.join(left.waiting, ",")
        <> " unread="
        <> string.join(left.unread, ","),
      )
    Error(f) -> Error(fault("erase")(f))
  }
}

// ------------------------------------------------------------------ smoke

fn expect(label: String, actual: a, wanted: a) -> Result(Nil, String) {
  case actual == wanted {
    True -> Ok(Nil)
    False ->
      Error(
        "smoke "
        <> label
        <> ": expected "
        <> string.inspect(wanted)
        <> " got "
        <> string.inspect(actual),
      )
  }
}

fn ok(label: String, r: Result(a, Fault)) -> Result(a, String) {
  result.map_error(r, fault("smoke " <> label))
}

/// Deterministic logical-clock run of every rule, including a stale timer.
pub fn memory_smoke() -> Result(Nil, String) {
  use d <- result.try(casedesk.app(casedesk.memory()))
  let s = runtime.memory(d.definition, dict.new()) |> runtime.checked
  let open = casedesk.OpenCase("c1", 100)
  use #(s, first) <- result.try(ok(
    "open",
    runtime.submit(s, "r1", d.manage, open),
  ))
  use _ <- result.try(expect(
    "open",
    first,
    runtime.Accepted(casedesk.Scheduled(100)),
  ))
  use s <- result.try(ok("clock", runtime.at(s, moment.timestamp(5))))
  use #(s, again) <- result.try(ok(
    "repeat",
    runtime.submit(s, "r1", d.manage, open),
  ))
  use _ <- result.try(expect("idempotent repeat", again, first))
  use _ <- result.try(expect(
    "reused id with other payload",
    result.is_error(runtime.submit(
      s,
      "r1",
      d.manage,
      casedesk.OpenCase("c1", 7),
    )),
    True,
  ))
  use #(s, dup) <- result.try(ok("dup", runtime.submit(s, "r2", d.manage, open)))
  use _ <- result.try(expect(
    "duplicate case",
    dup,
    runtime.Refused(casedesk.AlreadyExists),
  ))
  use s <- result.try(ok("clock", runtime.at(s, moment.timestamp(99))))
  use early <- result.try(ok("ready", runtime.ready(s, 10)))
  use _ <- result.try(expect("nothing early", early, []))
  use s <- result.try(ok("clock", runtime.at(s, moment.timestamp(100))))
  use old <- result.try(ok("ready", runtime.ready(s, 10)))
  use _ <- result.try(expect("one deadline", list.length(old), 1))
  use #(s, ext) <- result.try(ok(
    "extend",
    runtime.submit(s, "r3", d.manage, casedesk.Extend("c1", 50)),
  ))
  use _ <- result.try(expect(
    "extend",
    ext,
    runtime.Accepted(casedesk.Scheduled(150)),
  ))
  // A timer fetched before the extension must not escalate.
  use _ <- result.try(
    list.try_each(old, fn(t) {
      expect("stale ticket", runtime.deliver(s, t), Error(error.Obsolete))
    }),
  )
  use _ <- result.try(expect(
    "stale ticket ignored",
    dict.get(runtime.data(s), "c1"),
    Ok(casedesk.Case(casedesk.Open, 2, 150)),
  ))
  use s <- result.try(ok("clock", runtime.at(s, moment.timestamp(120))))
  use #(s, stale) <- result.try(ok(
    "stale",
    runtime.submit(s, "r4", d.deadline, casedesk.Deadline("c1", 1)),
  ))
  use _ <- result.try(expect(
    "stale timer",
    stale,
    runtime.Refused(casedesk.StaleTimer),
  ))
  use s <- result.try(ok("clock", runtime.at(s, moment.timestamp(150))))
  use due <- result.try(ok("ready", runtime.ready(s, 10)))
  use s <- result.try(
    list.try_fold(due, s, fn(s, t) {
      ok("deliver", runtime.deliver(s, t) |> result.map(fn(r) { r.0 }))
    }),
  )
  use _ <- result.try(expect(
    "escalated",
    dict.get(runtime.data(s), "c1"),
    Ok(casedesk.Case(casedesk.Escalated, 3, 150)),
  ))
  // The clock only moves forward: c2 opens at 150, due at 250.
  use #(s, opened) <- result.try(ok(
    "open c2",
    runtime.submit(s, "r5", d.manage, casedesk.OpenCase("c2", 100)),
  ))
  use _ <- result.try(expect(
    "open c2",
    opened,
    runtime.Accepted(casedesk.Scheduled(250)),
  ))
  use s <- result.try(ok("clock", runtime.at(s, moment.timestamp(160))))
  use #(s, res) <- result.try(ok(
    "resolve",
    runtime.submit(s, "r6", d.manage, casedesk.Resolve("c2")),
  ))
  use _ <- result.try(expect(
    "resolve",
    res,
    runtime.Accepted(casedesk.ClosedCase),
  ))
  use s <- result.try(ok("clock", runtime.at(s, moment.timestamp(10_000))))
  use left <- result.try(ok("ready", runtime.ready(s, 10)))
  use _ <- result.try(expect("resolve disarms", left, []))
  use #(s, again) <- result.try(ok(
    "resolve again",
    runtime.submit(s, "r7", d.manage, casedesk.Resolve("c2")),
  ))
  use _ <- result.try(expect(
    "resolve again",
    again,
    runtime.Refused(casedesk.NotOpen),
  ))
  use #(s, late) <- result.try(ok(
    "extend escalated",
    runtime.submit(s, "r8", d.manage, casedesk.Extend("c1", 10)),
  ))
  use _ <- result.try(expect(
    "extend escalated",
    late,
    runtime.Refused(casedesk.NotOpen),
  ))
  use #(_, bad) <- result.try(ok(
    "invalid",
    runtime.submit(s, "r9", d.manage, casedesk.OpenCase("c3", 0)),
  ))
  use _ <- result.map(expect(
    "invalid sla",
    bad,
    runtime.Refused(casedesk.InvalidDuration),
  ))
  io.println("smoke memory: ok")
}

fn await_case(
  opened: Opened,
  id: String,
  status: casedesk.Status,
  attempts: Int,
) -> Result(Nil, String) {
  use found <- result.try(case_of(opened, id))
  case found, attempts {
    Some(c), _ if c.status == status -> Ok(Nil)
    _, 0 ->
      Error(
        "smoke: case "
        <> id
        <> " never reached "
        <> casedesk.status_name(status)
        <> ", saw "
        <> string.inspect(found),
      )
    _, _ -> {
      process.sleep(100)
      await_case(opened, id, status, attempts - 1)
    }
  }
}

/// Uses the database `<PGDATABASE>_smoke` so serve data is never touched.
fn postgres_smoke(settings: Settings) -> Result(Nil, String) {
  let settings =
    config.Settings(
      ..settings,
      database: settings.database <> "_smoke",
      poll_ms: 50,
    )
  use _ <- result.try(migrate(settings))
  use _ <- result.try(migrate(settings))
  use opened <- result.try(open(settings))
  let d = opened.desk
  let store = runtime.checked(opened.store)
  use before <- result.try(ok("clock", runtime.now(store)))
  let run = unique()
  let a = run <> "-a"
  let b = run <> "-b"
  let c = run <> "-c"
  let req = fn(n) { run <> "-req-" <> n }
  use #(_, first) <- result.try(ok(
    "open a",
    runtime.submit(store, req("1"), d.manage, casedesk.OpenCase(a, 300)),
  ))
  use after <- result.try(ok("clock", runtime.now(store)))
  let #(before, after) = #(moment.unix(before), moment.unix(after))
  // The database stamps the turn: its deadline is 300 ms after a time
  // between the clock readings around it.
  use _ <- result.try(case first {
    runtime.Accepted(casedesk.Scheduled(due))
      if due >= before + 300 && due <= after + 300
    -> Ok(Nil)
    _ -> Error("smoke: open a scheduled " <> string.inspect(first))
  })
  use #(_, again) <- result.try(ok(
    "repeat a",
    runtime.submit(store, req("1"), d.manage, casedesk.OpenCase(a, 300)),
  ))
  use _ <- result.try(expect("idempotent repeat", again, first))
  use #(_, opened_b) <- result.try(ok(
    "open b",
    runtime.submit(store, req("2"), d.manage, casedesk.OpenCase(b, 300)),
  ))
  use #(_, ext) <- result.try(ok(
    "extend b",
    runtime.submit(store, req("3"), d.manage, casedesk.Extend(b, 600_000)),
  ))
  use b_due <- result.try(case opened_b {
    runtime.Accepted(casedesk.Scheduled(due)) -> Ok(due + 600_000)
    _ -> Error("smoke: open b answered " <> string.inspect(opened_b))
  })
  use _ <- result.try(expect(
    "extend b",
    ext,
    runtime.Accepted(casedesk.Scheduled(b_due)),
  ))
  use #(_, stale) <- result.try(ok(
    "stale b",
    runtime.submit(store, req("4"), d.deadline, casedesk.Deadline(b, 1)),
  ))
  use _ <- result.try(expect(
    "stale timer",
    stale,
    runtime.Refused(casedesk.StaleTimer),
  ))
  use #(_, _) <- result.try(ok(
    "open c",
    runtime.submit(store, req("5"), d.manage, casedesk.OpenCase(c, 300)),
  ))
  use #(_, res) <- result.try(ok(
    "resolve c",
    runtime.submit(store, req("6"), d.manage, casedesk.Resolve(c)),
  ))
  use _ <- result.try(expect(
    "resolve c",
    res,
    runtime.Accepted(casedesk.ClosedCase),
  ))
  use started <- result.try(start_tree(settings))
  let waited = await_case(opened, a, casedesk.Escalated, 100)
  let stopped = stop_supervisor(started.pid)
  use _ <- result.try(waited)
  use _ <- result.try(expect("graceful stop", stopped, Ok(Nil)))
  use bc <- result.try(case_of(opened, b))
  use _ <- result.try(expect(
    "b untouched",
    bc,
    Some(casedesk.Case(casedesk.Open, 2, b_due)),
  ))
  use cc <- result.try(case_of(opened, c))
  use _ <- result.try(expect(
    "c resolved",
    option.map(cc, fn(x) { x.status }),
    Some(casedesk.Resolved),
  ))
  use replay <- result.try(ok("replay", runtime.replay(store, req("1"))))
  use _ <- result.try(expect("replay", replay, runtime.Reproduced))
  use q <- result.try(ok("quarantined", runtime.quarantined(store, 10)))
  use _ <- result.map(expect("quarantine", q, []))
  io.println(
    "smoke postgres: ok database="
    <> settings.database
    <> " quarantined="
    <> int.to_string(list.length(q)),
  )
}
