//// Command line for the case review pilot. See README.md for operation.
////
////   migrate                          install/upgrade schema (owner role)
////   serve [seconds]                  supervised pool + delivery worker
////   submit <request-id> open <case> <sla_ms>
////   submit <request-id> extend <case> <extra_ms>
////   submit <request-id> resolve <case>
////   inspect [case]                   case state, backlog, quarantine
////   smoke [memory]                   self-check (memory, then PostgreSQL)

import folio/error.{type Fault}
import folio/port
import folio/runtime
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
import pilot/casedesk.{type Desk}
import pilot/config.{type Settings}
import pog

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
       pilot serve [seconds]
       pilot submit <request-id> open <case> <sla_ms>
       pilot submit <request-id> extend <case> <extra_ms>
       pilot submit <request-id> resolve <case>
       pilot inspect [case]
       pilot smoke [memory]"

pub fn main() -> Nil {
  let outcome = case args() {
    ["migrate"] -> with_settings(migrate)
    ["serve"] -> with_settings(serve(_, 0))
    ["serve", secs] ->
      case int.parse(secs) {
        Ok(n) if n > 0 -> with_settings(serve(_, n * 1000))
        _ -> Error(usage)
      }
    ["submit", request, ..rest] -> with_settings(submit(_, request, rest))
    ["inspect"] -> with_settings(inspect(_, None))
    ["inspect", id] -> with_settings(inspect(_, Some(id)))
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

fn open(
  settings: Settings,
) -> Result(#(Desk(port.Postgres), runtime.Store(port.Postgres)), String) {
  use pool <- result.try(connect(settings))
  use desk <- result.try(casedesk.app(settings.schema))
  runtime.open(desk.definition, pool)
  |> result.map(fn(store) { #(desk, store) })
  |> result.map_error(fn(f) {
    case f {
      error.SchemaChanged ->
        "schema "
        <> settings.schema
        <> " missing or drifted; run `migrate` as the schema owner"
      _ -> fault("open")(f)
    }
  })
}

// ---------------------------------------------------------------- migrate

fn migrate(settings: Settings) -> Result(Nil, String) {
  use pool <- result.try(connect(settings))
  use desk <- result.try(casedesk.app(settings.schema))
  use _ <- result.try(
    runtime.migrate(desk.definition, pool) |> result.map_error(fault("migrate")),
  )
  use _ <- result.map(
    runtime.open(desk.definition, pool) |> result.map_error(fault("verify")),
  )
  io.println("migrated and verified " <> config.describe(settings))
}

// ------------------------------------------------------------------ serve

fn observe(event: runtime.Event) -> Nil {
  case event {
    runtime.Processed(id, workflow, late, outcome) ->
      io.println(
        "delivered id="
        <> id
        <> " to="
        <> workflow
        <> " late_ms="
        <> int.to_string(late)
        <> " outcome="
        <> string.inspect(outcome),
      )
    runtime.Delayed(id, workflow, f) ->
      io.println_error(
        "delayed id="
        <> id
        <> " to="
        <> workflow
        <> " fault="
        <> string.inspect(f),
      )
    runtime.Unavailable(f) ->
      io.println_error("store unavailable fault=" <> string.inspect(f))
    runtime.Dropped(n) ->
      io.println_error("dropped events=" <> int.to_string(n))
  }
}

/// Pool first, then the delivery worker (rest-for-one: a pool restart also
/// restarts the worker, which re-opens and re-validates the store).
pub fn start_tree(
  settings: Settings,
) -> Result(actor.Started(supervisor.Supervisor), String) {
  let name = process.new_name("pilot_serve_pool")
  use desk <- result.try(casedesk.app(settings.schema))
  let worker =
    supervision.worker(fn() {
      case runtime.open(desk.definition, name) {
        Ok(store) ->
          runtime.supervised(store, settings.poll_ms, observe).start()
        Error(f) -> Error(actor.InitFailed(fault("open")(f)))
      }
    })
    |> supervision.timeout(10_000)
  supervisor.new(supervisor.RestForOne)
  |> supervisor.restart_tolerance(intensity: 5, period: 30)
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
    runtime.ReferenceViolation(t) -> "reference_violation " <> t
    runtime.InvariantViolation(name) -> "invariant_violation " <> name
  }
}

fn reply(r: casedesk.Reply) -> String {
  case r {
    casedesk.Scheduled(ms) -> " due_ms=" <> int.to_string(ms)
    casedesk.ClosedCase -> ""
  }
}

fn submit(settings: Settings, request: String, rest: List(String)) {
  use #(desk, store) <- result.try(open(settings))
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
  use #(desk, store) <- result.try(open(settings))
  use _ <- result.try(case id {
    None -> Ok(Nil)
    Some(id) -> {
      use found <- result.map(
        runtime.inspect(store, desk.case_of(id))
        |> result.map_error(fault("inspect")),
      )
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
    <> option.map(b.oldest_due, int.to_string) |> option.unwrap("-"),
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
  use d <- result.try(casedesk.app("casedesk_memory"))
  let s = runtime.memory(d.definition, Nil)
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
  use s <- result.try(ok("clock", runtime.at(s, 5)))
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
  use s <- result.try(ok("clock", runtime.at(s, 99)))
  use early <- result.try(ok("ready", runtime.ready(s, 10)))
  use _ <- result.try(expect("nothing early", early, []))
  use s <- result.try(ok("clock", runtime.at(s, 100)))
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
  use c <- result.try(ok("read", runtime.inspect(s, d.case_of("c1"))))
  use _ <- result.try(expect(
    "stale ticket ignored",
    c,
    Some(casedesk.Case(casedesk.Open, 2, 150)),
  ))
  use s <- result.try(ok("clock", runtime.at(s, 120)))
  use #(s, stale) <- result.try(ok(
    "stale",
    runtime.submit(s, "r4", d.deadline, casedesk.Deadline("c1", 1)),
  ))
  use _ <- result.try(expect(
    "stale timer",
    stale,
    runtime.Refused(casedesk.StaleTimer),
  ))
  use s <- result.try(ok("clock", runtime.at(s, 150)))
  use due <- result.try(ok("ready", runtime.ready(s, 10)))
  use s <- result.try(
    list.try_fold(due, s, fn(s, t) {
      ok("deliver", runtime.deliver(s, t) |> result.map(fn(r) { r.0 }))
    }),
  )
  use c <- result.try(ok("read", runtime.inspect(s, d.case_of("c1"))))
  use _ <- result.try(expect(
    "escalated",
    c,
    Some(casedesk.Case(casedesk.Escalated, 3, 150)),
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
  use s <- result.try(ok("clock", runtime.at(s, 160)))
  use #(s, res) <- result.try(ok(
    "resolve",
    runtime.submit(s, "r6", d.manage, casedesk.Resolve("c2")),
  ))
  use _ <- result.try(expect(
    "resolve",
    res,
    runtime.Accepted(casedesk.ClosedCase),
  ))
  use s <- result.try(ok("clock", runtime.at(s, 10_000)))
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
  store: runtime.Store(port.Postgres),
  desk: Desk(mode),
  id: String,
  status: casedesk.Status,
  attempts: Int,
) -> Result(Nil, String) {
  use found <- result.try(ok("poll", runtime.inspect(store, desk.case_of(id))))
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
      await_case(store, desk, id, status, attempts - 1)
    }
  }
}

/// Uses `<PILOT_SCHEMA>_smoke` so serve data is never touched.
fn postgres_smoke(settings: Settings) -> Result(Nil, String) {
  let settings =
    config.Settings(
      ..settings,
      schema: settings.schema <> "_smoke",
      poll_ms: 50,
    )
  use _ <- result.try(migrate(settings))
  use _ <- result.try(migrate(settings))
  use #(d, store) <- result.try(open(settings))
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
  let waited = await_case(store, d, a, casedesk.Escalated, 100)
  let stopped = stop_supervisor(started.pid)
  use _ <- result.try(waited)
  use _ <- result.try(expect("graceful stop", stopped, Ok(Nil)))
  use bc <- result.try(ok("read b", runtime.inspect(store, d.case_of(b))))
  use _ <- result.try(expect(
    "b untouched",
    bc,
    Some(casedesk.Case(casedesk.Open, 2, b_due)),
  ))
  use cc <- result.try(ok("read c", runtime.inspect(store, d.case_of(c))))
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
    "smoke postgres: ok schema="
    <> settings.schema
    <> " quarantined="
    <> int.to_string(list.length(q)),
  )
}
