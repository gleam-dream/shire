//// Stopping or killing the delivery worker while a turn or an outlet
//// callback is running.
////
//// - Graceful stop during an outlet callback drains it: the item commits
////   once and stop returns afterwards.
//// - Killing the worker during an outlet callback leaves the item pending
////   with no receipt; the restarted worker calls the receiver again with
////   the same stable ID (at least once, never claimed exactly once).
//// - Killing the worker while its transaction waits on a lock leaves no
////   change, receipt or acknowledgement; the item is delivered once later.
//// - Graceful stop while a transaction waits on a lock commits it once.

import adversity_shutdown/sql
import adversity_support as s
import check
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/option.{Some}
import gleam/otp/actor
import gleam/result
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import installed
import pog
import reminders
import shire/codec
import shire/context
import shire/error
import shire/port
import shire/runtime
import shire/workflow

@external(erlang, "adversity_ffi", "supervisor_worker")
fn supervisor_worker(sup: process.Pid) -> process.Pid

@external(erlang, "adversity_ffi", "kill")
fn kill(pid: process.Pid) -> Nil

type Entered =
  #(String, process.Subject(Nil))

type Grants {
  Grants(
    program: context.Definition(port.Postgres),
    grant: workflow.Address(String, Nil, Nil),
    pay: workflow.Outlet(#(String, Int)),
  )
}

// A subscriber is granted once, and the grant is owed until it is paid.
fn grants() -> Grants {
  let ctx =
    context.rooted("adversity_shutdown", codec.text) |> context.revision(1)
  let #(ctx, pay) =
    workflow.outlet(ctx, "pay", codec.pair(codec.text, codec.integer))
  let #(ctx, grant) =
    workflow.at(
      ctx,
      "grant",
      command: codec.text,
      key: fn(s) { s },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let granting =
    workflow.define(
      grant,
      port.postgres(
        load: fn(db, id) {
          use grant <- result.map(port.one(db, sql.granted(_, id)))
          #(grant.found, Nil)
        },
        save: fn(db, s) { port.wrote(db, sql.grant(_, s.command), rows: 1) },
      ),
      decide: fn(granted, _, _, _) {
        case granted {
          True -> workflow.Refuse(Nil)
          False -> workflow.Owe(Nil)
        }
      },
      evolve: fn(_, _) { True },
      react: fn(s, _) { [workflow.publish(pay, #(s.command, 10))] },
    )
  let assert Ok(program) =
    ctx
    |> context.workflow(granting)
    |> context.build
  Grants(program, grant, pay)
}

// The receiver announces each call and waits to be released, like a
// remote API that has not answered yet.
fn gated(entered: process.Subject(Entered)) {
  fn(id: String, _cmd: #(String, Int), _t: Timestamp) {
    let gate = process.new_subject()
    process.send(entered, #(id, gate))
    case process.receive(gate, 20_000) {
      Ok(Nil) -> Ok(Nil)
      Error(_) -> Error(error.RetryLater("gate closed"))
    }
  }
}

fn pending(admin: pog.Connection, schema: String) -> Int {
  s.scalar(admin, "SELECT count(*) FROM " <> schema <> ".shire_pending")
}

fn receipts(admin: pog.Connection, schema: String, machine: String) -> Int {
  s.scalar(
    admin,
    "SELECT count(*) FROM "
      <> schema
      <> ".shire_journal WHERE machine='"
      <> machine
      <> "'",
  )
}

fn stop_in_background(
  run: actor.Started(runtime.Runner),
) -> process.Subject(Result(Nil, error.Fault)) {
  let done = process.new_subject()
  process.spawn(fn() { process.send(done, runtime.stop(run.data)) })
  done
}

fn outlet_stop(pool, admin: pog.Connection) -> Nil {
  let app = grants()
  installed.emptied(pool, "adversity_shutdown")
  let db = installed.open(app.program, pool) |> runtime.checked
  let entered = process.new_subject()
  let assert Ok(db) =
    runtime.connect(
      db,
      app.pay,
      one_at_a_time_by: fn(_) { "" },
      to: gated(entered),
    )
  let assert Ok(#(_, runtime.Owed)) = runtime.submit(db, "g", app.grant, "user")
  let assert Ok(run) = runtime.start(db, duration.milliseconds(10))
  let assert Ok(#(id, gate)) = process.receive(entered, 10_000)
  let stopped = stop_in_background(run)
  // Stop waits for the callback; nothing is committed meanwhile.
  let assert Error(_) = process.receive(stopped, 300)
  s.check(
    pending(admin, "adversity_shutdown") == 1,
    "still pending in callback",
  )
  process.send(gate, Nil)
  let assert Ok(Ok(Nil)) = process.receive(stopped, 15_000)
  s.check(pending(admin, "adversity_shutdown") == 0, "drained item committed")
  s.check(receipts(admin, "adversity_shutdown", "pay") == 1, "one receipt")
  let assert Error(_) = process.receive(entered, 200)
  s.check(id != "", "stable id")
}

fn outlet_kill(pool, admin: pog.Connection) -> Nil {
  let app = grants()
  installed.emptied(pool, "adversity_shutdown")
  let db = installed.open(app.program, pool) |> runtime.checked
  let entered = process.new_subject()
  let assert Ok(db) =
    runtime.connect(
      db,
      app.pay,
      one_at_a_time_by: fn(_) { "" },
      to: gated(entered),
    )
  let assert Ok(#(_, runtime.Owed)) = runtime.submit(db, "g", app.grant, "user")
  let assert Ok(run) = runtime.start(db, duration.milliseconds(10))
  let assert Ok(#(first, _)) = process.receive(entered, 10_000)
  // The receiver may already have acted. Killing the worker loses only
  // the local acknowledgement.
  kill(supervisor_worker(run.pid))
  s.check(pending(admin, "adversity_shutdown") == 1, "item still pending")
  s.check(receipts(admin, "adversity_shutdown", "pay") == 0, "no receipt")
  // The supervisor restarts the worker, which calls again with the same ID.
  let assert Ok(#(second, gate)) = process.receive(entered, 10_000)
  s.check(first == second, "redelivery used the same stable ID")
  process.send(gate, Nil)
  s.until(
    fn() { pending(admin, "adversity_shutdown") == 0 },
    10_000,
    "redelivered item did not commit",
  )
  s.check(receipts(admin, "adversity_shutdown", "pay") == 1, "one receipt")
  let assert Ok(_) = runtime.stop(run.data)
  let assert Error(_) = process.receive(entered, 200)
  Nil
}

// Hold the counts table so the delivery's INSERT waits on a lock inside
// its transaction, then act on the worker.
fn locked_turn(pool, admin: pog.Connection, graceful: Bool) -> Nil {
  let assert Ok(app) = reminders.new(reminders.postgres())
  installed.emptied(pool, "reminders")
  let db = installed.open(app.program, pool) |> runtime.checked
  let lock = process.new_subject()
  let release = process.new_subject()
  process.spawn(fn() {
    let assert Ok(_) =
      pog.transaction(admin, fn(conn) {
        s.sql(conn, "LOCK TABLE reminders.counts IN SHARE MODE")
        let inner = process.new_subject()
        process.send(lock, inner)
        let assert Ok(Nil) = process.receive(inner, 20_000)
        Ok(Nil)
      })
    process.send(release, Nil)
  })
  let assert Ok(unlock) = process.receive(lock, 5000)
  let assert Ok(_) = runtime.submit(db, "s", app.start, "x")
  let assert Ok(run) = runtime.start(db, duration.milliseconds(5))
  let waiting = fn() {
    s.scalar(
      admin,
      "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type='Lock' AND query LIKE 'INSERT INTO reminders.counts%'",
    )
    >= 1
  }
  s.until(waiting, 5000, "delivery never waited on the lock")
  case graceful {
    False -> {
      let backend =
        s.scalar(
          admin,
          "SELECT min(pid) FROM pg_stat_activity WHERE wait_event_type='Lock' AND query LIKE 'INSERT INTO reminders.counts%'",
        )
      kill(supervisor_worker(run.pid))
      // The pool disconnects the dead holder's session, which rolls back
      // the open transaction before the lock is released.
      s.until(
        fn() {
          s.scalar(
            admin,
            "SELECT count(*) FROM pg_stat_activity WHERE pid="
              <> int.to_string(backend),
          )
          == 0
        },
        5000,
        "the killed worker's session survived",
      )
      process.send(unlock, Nil)
      let assert Ok(Nil) = process.receive(release, 5000)
      // The killed attempt left nothing behind. The restarted worker
      // delivers the item exactly once.
      s.until(
        fn() { reminders.reminded(pool, "x") == Some(1) },
        15_000,
        "killed turn was not redelivered",
      )
      let assert Ok(_) = runtime.stop(run.data)
      Nil
    }
    True -> {
      let stopped = stop_in_background(run)
      let assert Error(_) = process.receive(stopped, 200)
      process.send(unlock, Nil)
      let assert Ok(Nil) = process.receive(release, 5000)
      let assert Ok(Ok(Nil)) = process.receive(stopped, 15_000)
      // Stopped, and the drained turn committed once.
      s.check(
        reminders.reminded(pool, "x") == Some(1),
        "drained turn committed",
      )
    }
  }
  s.check(pending(admin, "reminders") == 0, "nothing left pending")
  s.check(receipts(admin, "reminders", "reminder") == 1, "one delivery receipt")
  s.check(
    s.scalar(
      admin,
      "SELECT count(*) FROM pg_stat_activity WHERE state LIKE 'idle in transaction%'",
    )
      == 0,
    "no transaction left open by the killed worker",
  )
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  outlet_stop(pool, admin)
  outlet_kill(pool, admin)
  locked_turn(pool, admin, False)
  locked_turn(pool, admin, True)
  io.println(
    "Shutdown: stop during an outlet callback or a lock-blocked turn committed it once before returning; killing the worker mid-callback left it pending and the receiver was called again with the same ID; killing it mid-transaction left no change and the item was delivered once",
  )
}
