//// Chaos on real Postgres: copies of the reference flow, each its own OS
//// process running a `shire/driver`, while a seeded, logged
//// fault plan kills copies mid-turn, terminates backends, stalls the
//// database, drops every connection, loses commit replies (through the
//// test proxy) and restarts everything; then an audit. Not a test: start
//// the database (`sh scripts/test-db.sh start`) and run
////
////     CHAOS_SEED=1 gleam run -m flow_chaos
////
//// CHAOS_COPIES (3), CHAOS_ORDERS (120) and CHAOS_SECONDS (40) shape the
//// run. It works in schemas of its own, one per state machine, or one for
//// them all with CHAOS_SHARED set, the issuer's record in the first of
//// them, and drops them at the end; it stops every copy and proxy it
//// started. A copy halts when the run that started it stops, however it
//// stops, and the next run sweeps the schemas an interrupted one left.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import pog
import rig
import shire.{Applied, NotWritten, Owed, Unknown}
import shire/contract
import shire/driver
import shire/memory
import shire/system
import shire_conformance/flow/app
import shire_conformance/flow/invariants
import shire_conformance/flow/order
import shire_conformance/flow/outside
import shire_conformance/support/random
import shire_postgres as postgres

pub fn main() -> Nil {
  quiet_logger()
  case getenv("CHAOS_ROLE") {
    Ok("copy") -> copy()
    Ok("probe") -> probe()
    _ -> coordinate()
  }
}

fn env_int(name: String, default: Int) -> Int {
  getenv(name) |> result.try(int.parse) |> result.unwrap(default)
}

fn say(text: String) -> Nil {
  io.println("[" <> int.to_string(system_ms() % 1_000_000) <> "] " <> text)
}

// The shared setup: where each state machine lives, and the issuer's record.

/// The issuer's record: a table in the schema of the run's first state
/// machine, so that it goes with the run's schemas.
fn issued_table(schemas: List(#(String, String))) -> String {
  let assert [#(_, schema), ..] = schemas
  schema <> ".chaos_issued"
}

/// The flow on `pool`, its state machines in the schemas named, on the wall
/// clock, its issuer recording what it authorizes in Postgres so every
/// copy and the audit see one record.
fn flow_on(
  pool: pog.Connection,
  schemas: List(#(String, String)),
  tag: String,
) -> app.App {
  let assert Ok(app) = try_flow_on(pool, schemas, tag)
  app
}

/// As `flow_on`, or the problems that kept it from starting.
fn try_flow_on(
  pool: pog.Connection,
  schemas: List(#(String, String)),
  tag: String,
) -> Result(app.App, List(system.Problem)) {
  let stores =
    list.map(schemas, fn(one) {
      let assert Ok(schema) = postgres.schema(one.1)
      postgres.store(contract.name(one.0), pool, schema)
    })
  let assert Ok(backend) = postgres.backend(stores, postgres.wall_clock)
  let #(plan, handles) =
    app.plan_issuing(
      rig.postgres(),
      tag,
      True,
      duration.minutes(30),
      issuer(pool, issued_table(schemas)),
    )
  app.try_start(
    tag,
    rig.postgres(),
    memory.clock(at: app.t0()),
    backend,
    plan,
    handles,
  )
}

/// The issuer: authorizes once per key, for good, in its own table; its
/// answer may still be lost on the way back (the copy dies, the proxy
/// drops it), and the order asks again under the same key.
fn issuer(pool: pog.Connection, issued_table: String) {
  fn(_id, issue: outside.Issue) {
    case
      pog.query(
        "INSERT INTO "
        <> issued_table
        <> " (key, order_id) VALUES ($1, $2) ON CONFLICT (key) DO NOTHING",
      )
      |> pog.parameter(pog.text(issue.key))
      |> pog.parameter(pog.text(issue.order))
      |> pog.execute(pool)
    {
      Ok(_) -> system.Finished(Ok(outside.Authorized))
      Error(error) ->
        system.Finished(Error(contract.Uncertain(string.inspect(error))))
    }
  }
}

fn authorizations(
  pool: pog.Connection,
  issued_table: String,
) -> Dict(String, outside.Issue) {
  let assert Ok(returned) =
    pog.query("SELECT key, order_id FROM " <> issued_table)
    |> pog.returning({
      use key <- decode.field(0, decode.string)
      use order <- decode.field(1, decode.string)
      decode.success(#(key, order))
    })
    |> pog.execute(pool)
  returned.rows
  |> list.map(fn(row) { #(row.0, outside.Issue(row.0, row.1, "", "", 0, 0, 0)) })
  |> dict.from_list
}

fn schemas_text(schemas: List(#(String, String))) -> String {
  list.map(schemas, fn(one) { one.0 <> "=" <> one.1 }) |> string.join(",")
}

fn schemas_of(text: String) -> List(#(String, String)) {
  string.split(text, ",")
  |> list.map(fn(one) {
    let assert Ok(#(name, schema)) = string.split_once(one, "=")
    #(name, schema)
  })
}

// A copy: its own OS process, running a `shire/driver`.

fn copy() -> Nil {
  exit_with_parent()
  let assert Ok(port) = getenv("CHAOS_PORT") |> result.try(int.parse)
  let assert Ok(schemas) = getenv("CHAOS_SCHEMAS") |> result.map(schemas_of)
  let assert Ok(name) = getenv("CHAOS_NAME")
  let pool = boot_pool(port, name, 1)
  let s = start_copy_flow(pool, schemas, name, 0)
  say("copy " <> name <> " up")
  let assert Ok(started) =
    driver.start(s.system, driver.defaults(), driver.real_time())
  watch_driver(started.data, name, None)
}

/// A copy's pool, once it answers: with the database dropping connections
/// a first probe can fail, or crash in the client; a copy tries again,
/// as a service restarted by its host would.
fn boot_pool(port: Int, name: String, tries: Int) -> pog.Connection {
  case rescue(fn() { rig.pool_on(port, user: "shire", size: 4) }) {
    Ok(pool) -> pool
    Error(why) -> {
      say(
        "copy "
        <> name
        <> " found no database (try "
        <> int.to_string(tries)
        <> "): "
        <> string.slice(why, 0, 120),
      )
      process.sleep(500)
      boot_pool(port, name, tries + 1)
    }
  }
}

@external(erlang, "postgres_test_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)

/// Starting checks every state machine's tables through the pool; with the
/// database dropping connections that can fail, and says so: a copy tries
/// again.
fn start_copy_flow(pool, schemas, name: String, tries: Int) -> app.App {
  case try_flow_on(pool, schemas, "copy") {
    Ok(s) -> s
    Error(problems) -> {
      let why = string.inspect(problems)
      say(
        "copy "
        <> name
        <> " could not start (try "
        <> int.to_string(tries + 1)
        <> "): "
        <> string.slice(why, 0, 120),
      )
      process.sleep(200)
      start_copy_flow(pool, schemas, name, tries + 1)
    }
  }
}

/// Say when a copy's driver starts failing and when it recovers, as its
/// status shows it, five times a second.
fn watch_driver(
  driver: process.Subject(driver.Message),
  name: String,
  failing: Option(#(Int, Int)),
) -> Nil {
  process.sleep(200)
  let assert Ok(status) = driver.status(driver, 60_000)
  let failing = case status.last_error, failing {
    Some(error), None -> {
      say(
        "copy "
        <> name
        <> " store failed: "
        <> string.slice(string.inspect(error), 0, 160),
      )
      Some(#(monotonic_ms(), status.failures))
    }
    None, Some(#(since, failures)) -> {
      say(
        "copy "
        <> name
        <> " recovered after "
        <> int.to_string(status.failures - failures + 1)
        <> " failures in "
        <> int.to_string(monotonic_ms() - since)
        <> " ms",
      )
      None
    }
    _, failing -> failing
  }
  watch_driver(driver, name, failing)
}

// The pgo dead-connection probe: a pool's connections closed by the
// server while idle, then queried every 100 ms.

fn probe() -> Nil {
  let assert Ok(_) = rig.database()
  let admin = rig.pool(user: "shire", size: 1)
  list.each([1, 4], fn(size) {
    let pool = rig.pool(user: "shire", size:)
    // Touch every connection, so each has run a query.
    list.each(upto(size * 2), fn(_) {
      let _ = pog.query("SELECT 'probe_me'") |> pog.execute(pool)
      Nil
    })
    let assert Ok(killed) =
      pog.query(
        "SELECT count(pg_terminate_backend(pid))::int FROM pg_stat_activity
         WHERE query LIKE '%probe_me%' AND query NOT LIKE '%pg_terminate%'",
      )
      |> pog.returning(decode.field(0, decode.int, decode.success))
      |> pog.execute(admin)
    process.sleep(300)
    let started = monotonic_ms()
    let tries =
      list.map(upto(120), fn(_) {
        let at = monotonic_ms() - started
        let tried = pog.query("SELECT 1") |> pog.execute(pool)
        process.sleep(100)
        case tried {
          Ok(_) -> #(at, ".")
          Error(_) -> #(at, "x")
        }
      })
    let failures = list.filter(tries, fn(t) { t.1 == "x" })
    let last =
      list.last(failures) |> result.map(fn(t) { t.0 }) |> result.unwrap(0)
    say(
      "pool of "
      <> int.to_string(size)
      <> ", "
      <> string.inspect(killed.rows)
      <> " connections closed by the server, 120 queries 100 ms apart: "
      <> string.join(list.map(tries, fn(t) { t.1 }), "")
      <> " ("
      <> int.to_string(list.length(failures))
      <> " failed, the last at "
      <> int.to_string(last)
      <> " ms)",
    )
  })
}

// The coordinator.

type Copy {
  Copy(name: String, port: Port)
}

type Port

type Sent {
  Sent(id: String, answer: String, customer: String, amount: Int)
}

fn coordinate() -> Nil {
  let seed = env_int("CHAOS_SEED", 1)
  let copies = env_int("CHAOS_COPIES", 3)
  let orders = env_int("CHAOS_ORDERS", 120)
  let seconds = env_int("CHAOS_SECONDS", 40)
  let assert Ok(_) = rig.database()
  let admin = rig.pool(user: "shire", size: 3)
  let shared = case getenv("CHAOS_SHARED") {
    Ok(_) -> Some(rig.fresh_schema("chaos_shared"))
    Error(Nil) -> None
  }
  let schemas =
    list.map(app.names(), fn(name) {
      let schema =
        option.lazy_unwrap(shared, fn() {
          rig.fresh_schema("chaos_" <> contract.name_text(name))
        })
      let assert Ok(Nil) = postgres.install(admin, schema)
      #(contract.name_text(name), postgres.schema_name(schema))
    })
  let assert Ok(_) =
    pog.query(
      "CREATE TABLE "
      <> issued_table(schemas)
      <> " (key text PRIMARY KEY, order_id text NOT NULL)",
    )
    |> pog.execute(admin)
  let #(port, proxy) = proxy_start(rig.port())
  say(
    "chaos seed "
    <> int.to_string(seed)
    <> ": "
    <> int.to_string(copies)
    <> " copies, "
    <> int.to_string(orders)
    <> " orders, "
    <> int.to_string(seconds)
    <> " s of faults, proxy on "
    <> int.to_string(port),
  )
  let start_copy = fn(i: Int) {
    let name = "c" <> int.to_string(i)
    Copy(name, spawn_copy(name, port, schemas_text(schemas), rig.port()))
  }
  let running = list.map(upto(copies), start_copy)
  // The caller: its own pool through the proxy, so lost commit replies
  // reach its answers too.
  let caller_pool = rig.pool_on(port, user: "shire", size: 4)
  let caller = flow_on(caller_pool, schemas, "caller")
  let customers = list.map(upto(6), fn(i) { "cu" <> int.to_string(i) })
  list.each(customers, fn(c) {
    let assert Applied(Nil) = insist_limit(caller, c, 0) as "a limit is set"
  })
  // The feeder opens orders through the chaos.
  let fed = process.new_subject()
  process.spawn(fn() {
    let sent =
      list.map(upto(orders), fn(i) {
        let id = "o" <> int.to_string(i)
        let customer = "cu" <> int.to_string(1 + i % 6)
        let amount = 10 + i * 7 % 90
        let answer = app.open_with(caller, id, customer, customer, amount, 60)
        process.sleep(seconds * 1000 / orders / 2)
        Sent(id, describe(answer), customer, amount)
      })
    process.send(fed, sent)
  })
  // The fault plan.
  let rng = random.Random(seed)
  let #(running, log) =
    faults(
      rng,
      running,
      start_copy,
      admin,
      proxy,
      schemas,
      monotonic_ms() + seconds * 1000,
      [],
    )
  let assert Ok(sent) = process.receive(fed, 600_000)
  say("faults over: " <> int.to_string(list.length(log)) <> " injected")
  // Heal: every copy started again, then wait for quiet.
  list.each(running, fn(c) { stop_copy(c) })
  let running = list.map(upto(copies), start_copy)
  // The audit reads straight from the database, not through the proxy.
  let auditor = flow_on(rig.pool(user: "shire", size: 4), schemas, "audit")
  // A call begun by a copy that was killed is answered uncertain only
  // once its patience lapses, so quiet may take that long besides.
  let longest =
    duration.to_seconds(outside.issuer_patience()) *. 1000.0
    |> float.round
  let quiet = wait_quiet(auditor, 0, monotonic_ms() + 180_000 + longest)
  say("quiet: " <> string.inspect(quiet))
  list.each(running, stop_copy)
  audit(auditor, admin, schemas, sent)
  rig.finish()
}

fn insist_limit(s: app.App, customer: String, tries: Int) {
  case app.set_limit_as(s, "limit:" <> customer, customer, 300), tries {
    Applied(Nil), _ -> Applied(Nil)
    other, 20 -> other
    _, _ -> {
      process.sleep(100)
      insist_limit(s, customer, tries + 1)
    }
  }
}

fn describe(answer) -> String {
  case answer {
    Applied(Nil) -> "applied"
    // Applied, its answer owed until the order rests.
    Owed -> "owed"
    Unknown(_) -> "unknown"
    NotWritten(why) -> "not written: " <> string.inspect(why)
    other -> string.inspect(other)
  }
}

/// The faults CHAOS_FAULTS names (comma separated, as printed), or all.
fn allowed(all: List(Fault)) -> List(Fault) {
  case getenv("CHAOS_FAULTS") {
    Error(Nil) -> all
    Ok(names) -> {
      let names = string.split(names, ",")
      list.filter(all, fn(f) { list.contains(names, string.inspect(f)) })
    }
  }
}

type Fault {
  KillCopy
  KillAll
  Terminate
  DropAll
  Stall
  LoseReply
  LoseCommit
}

fn faults(
  rng,
  running: List(Copy),
  start_copy,
  admin,
  proxy,
  schemas,
  until: Int,
  log,
) {
  case monotonic_ms() >= until {
    True -> #(running, list.reverse(log))
    False -> {
      let #(pause, rng) = random.pick(rng, [200, 400, 800, 1500])
      process.sleep(pause)
      let #(fault, rng) =
        random.pick(
          rng,
          allowed([
            KillCopy,
            KillCopy,
            Terminate,
            Terminate,
            DropAll,
            Stall,
            LoseReply,
            LoseCommit,
            KillAll,
          ]),
        )
      say("fault: " <> string.inspect(fault))
      let running = case fault {
        KillCopy -> {
          let #(victim, _) = random.pick(rng, running)
          kill_copy(victim)
          list.map(running, fn(c) {
            case c.name == victim.name {
              True -> {
                let assert Ok(i) = int.parse(string.drop_start(c.name, 1))
                start_copy(i)
              }
              False -> c
            }
          })
        }
        KillAll -> {
          list.each(running, kill_copy)
          list.map(running, fn(c) {
            let assert Ok(i) = int.parse(string.drop_start(c.name, 1))
            start_copy(i)
          })
        }
        Terminate -> {
          let _ =
            pog.query(
              "SELECT pg_terminate_backend(pid) FROM pg_stat_activity
               WHERE datname = 'shire_test' AND pid <> pg_backend_pid()
                 AND query LIKE '%chaos\\_%' AND random() < 0.3",
            )
            |> pog.execute(admin)
          running
        }
        DropAll -> {
          let _ =
            pog.query(
              "SELECT pg_terminate_backend(pid) FROM pg_stat_activity
               WHERE datname = 'shire_test' AND pid <> pg_backend_pid()
                 AND query LIKE '%chaos\\_%'",
            )
            |> pog.execute(admin)
          running
        }
        Stall -> {
          // Lock the orders' and the credit's records for 1.5 s: every
          // turn of theirs waits, up to its lock budget.
          let tables =
            list.filter_map(schemas, fn(one: #(String, String)) {
              case one.0 {
                "orders" | "credit" -> Ok(one.1 <> ".shire_records")
                _ -> Error(Nil)
              }
            })
            |> list.unique
          let _ =
            pog.transaction(admin, fn(conn) {
              let _ =
                pog.query(
                  "LOCK TABLE "
                  <> string.join(tables, ", ")
                  <> " IN EXCLUSIVE MODE",
                )
                |> pog.execute(conn)
              let _ =
                pog.query("SELECT 1 FROM pg_sleep(1.5)") |> pog.execute(conn)
              Ok(Nil)
            })
          running
        }
        LoseReply -> {
          proxy_arm(proxy, ReplyLost)
          running
        }
        LoseCommit -> {
          proxy_arm(proxy, CommitLost)
          running
        }
      }
      faults(rng, running, start_copy, admin, proxy, schemas, until, [
        fault,
        ..log
      ])
    }
  }
}

/// Wait until the system has been at rest for two seconds in a row.
fn wait_quiet(caller: app.App, quiet_since: Int, deadline: Int) {
  case monotonic_ms() > deadline {
    True -> Error("not quiet in time")
    False -> {
      process.sleep(500)
      case resting(caller) {
        True ->
          case quiet_since {
            0 -> wait_quiet(caller, monotonic_ms(), deadline)
            since ->
              case monotonic_ms() - since > 2000 {
                True -> Ok(Nil)
                False -> wait_quiet(caller, since, deadline)
              }
          }
        False -> wait_quiet(caller, 0, deadline)
      }
    }
  }
}

/// Whether the copies have brought the system to rest, read without
/// taking any work (`pending` would claim what it lists, and hold it from
/// the copies): no reader behind, nothing tried again, no timer overdue
/// and nothing else the reconciliation finds two seconds late.
fn resting(s: app.App) -> Bool {
  case
    system.watch(s.system),
    system.reconcile(s.system, duration.seconds(2), [])
  {
    Ok(watch), Ok(report) ->
      watch.retrying == 0
      && list.all(watch.lag, fn(lag) { lag.lines == 0 })
      && report.violations == []
      && report.trying == []
    _, _ -> False
  }
}

// The audit.

fn audit(s: app.App, admin, schemas, sent: List(Sent)) -> Nil {
  let keys = list.map(sent, fn(one) { one.id })
  // Each unknown, asked again first: resolves to one or the other. An open
  // that was never written is written now, with no copy running to relay
  // what it asks: the auditor steps its own system until nothing is due,
  // so that what the audit opened ends, or the reconciliation after
  // reports it.
  let unknowns = list.filter(sent, fn(one) { one.answer == "unknown" })
  list.each(unknowns, fn(one) {
    let assert Ok(recorded) =
      s.backend.recorded(
        order.name(),
        contract.partition(one.id),
        contract.id("open:" <> one.id),
      )
    let again =
      describe(app.open_with(
        s,
        one.id,
        one.customer,
        one.customer,
        one.amount,
        60,
      ))
    say(
      "unknown "
      <> one.id
      <> ": "
      <> case recorded {
        Some(_) -> "it was written"
        None -> "it was not written"
      }
      <> "; asked again: "
      <> again,
    )
  })
  let assert Ok(stepped) = system.settle(s.system)
  say("audit stepped: " <> int.to_string(stepped) <> " pieces of work")
  let scope =
    invariants.Scope(..app.scope(s), authorizations: fn() {
      authorizations(admin, issued_table(schemas))
    })
  let assert Ok(report) =
    system.reconcile(
      s.system,
      duration.minutes(1),
      invariants.all(scope, settled: True),
    )
  say(
    "reconcile: "
    <> int.to_string(list.length(report.violations))
    <> " violations, "
    <> int.to_string(list.length(report.parked))
    <> " parked, "
    <> int.to_string(list.length(report.trying))
    <> " trying, "
    <> int.to_string(list.length(report.owed))
    <> " answers owed",
  )
  list.each(list.take(report.violations, 20), fn(v) {
    say("  violation: " <> string.inspect(v))
  })
  list.each(list.take(report.parked, 10), fn(p) {
    say("  parked: " <> string.inspect(p))
  })
  list.each(list.take(report.trying, 10), fn(p) {
    say("  trying: " <> string.inspect(p))
  })
  // What each caller was told, against what is visible.
  let by = list.group(sent, fn(one) { one.answer })
  dict.each(by, fn(answer, ones) {
    say(
      "answered "
      <> answer
      <> ": "
      <> int.to_string(list.length(ones))
      <> case answer {
        "applied" | "owed" -> ""
        _ ->
          " ("
          <> string.join(list.map(list.take(ones, 60), fn(o) { o.id }), " ")
          <> ")"
      },
    )
  })
  let visible = fn(id: String) { app.order(s, id) != order.New }
  let applied_lost =
    list.filter(sent, fn(one) {
      { one.answer == "applied" || one.answer == "owed" } && !visible(one.id)
    })
  let not_written_seen =
    list.filter(sent, fn(one) {
      string.starts_with(one.answer, "not written") && visible(one.id)
    })
  say(
    "applied but not visible: "
    <> string.inspect(list.map(applied_lost, fn(o) { o.id })),
  )
  say(
    "not written but visible: "
    <> string.inspect(list.map(not_written_seen, fn(o) { o.id })),
  )
  let outcomes =
    list.group(keys, fn(id) {
      case app.act(s, id) {
        app.NotOpened -> "not opened"
        app.Issued(_) -> "issued"
        other -> string.inspect(other) |> string.slice(0, 40)
      }
    })
  dict.each(outcomes, fn(outcome, ids) {
    say("outcome " <> outcome <> ": " <> int.to_string(list.length(ids)))
  })
}

fn upto(n: Int) -> List(Int) {
  int.range(from: n, to: 0, with: [], run: list.prepend)
}

// The copies as OS processes.

@external(erlang, "postgres_test_ffi", "spawn_copy")
fn spawn_copy(name: String, port: Int, schemas: String, db_port: Int) -> Port

@external(erlang, "postgres_test_ffi", "kill_copy")
fn kill_os(port: Port) -> Nil

@external(erlang, "postgres_test_ffi", "stop_copy")
fn stop_os(port: Port) -> Nil

fn kill_copy(copy: Copy) -> Nil {
  say("kill -9 copy " <> copy.name)
  kill_os(copy.port)
}

fn stop_copy(copy: Copy) -> Nil {
  stop_os(copy.port)
}

type Proxy

type Arming {
  ReplyLost
  CommitLost
}

@external(erlang, "postgres_test_ffi", "proxy_start")
fn proxy_start(target: Int) -> #(Int, Proxy)

@external(erlang, "postgres_test_ffi", "proxy_arm")
fn proxy_arm(proxy: Proxy, how: Arming) -> Nil

@external(erlang, "os", "system_time")
fn os_time(unit: Atom) -> Int

type Atom

@external(erlang, "erlang", "binary_to_atom")
fn atom(name: String) -> Atom

fn system_ms() -> Int {
  os_time(atom("millisecond"))
}

@external(erlang, "postgres_test_ffi", "exit_with_parent")
fn exit_with_parent() -> Nil

@external(erlang, "postgres_test_ffi", "quiet_logger")
fn quiet_logger() -> Nil

@external(erlang, "postgres_test_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)

@external(erlang, "postgres_test_ffi", "monotonic_ms")
fn monotonic_ms() -> Int
