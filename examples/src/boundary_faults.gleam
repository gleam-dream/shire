//// Faults at the transaction boundary (review R12).
////
//// One rule decides what a failed attempt means. A failure before COMMIT
//// is sent, returned or raised by the driver, committed nothing: the
//// attempt is retried within the call's limit, then `Busy`. A failure while
//// COMMIT is outstanding is `Uncertain`. No driver exception reaches the
//// caller, and none counts as a `callback` failure of a delivered item.
////
//// - A statement that fails as a lost connection or a server shutdown,
////   before COMMIT, is retried; so is a backend terminated for real.
//// - The driver raising on a statement (pog 4.1 raises for error shapes it
////   cannot convert, such as `einval`) is retried, not raised. The raise is
////   injected by `boundary_faults_ffi`, which wraps `pog_ffi` in this VM.
//// - So is one that raises on BEGIN, or on the ROLLBACK after an exception of
////   the application: nobody knows what the connection is good for.
//// - The driver raising once COMMIT is sent is `Uncertain`, not raised.
//// - Before COMMIT the failing statement is once the application's, in the
////   port that `step` saves with, and once Shire's: the receipt that `bare`
////   goes on to, because its port runs no statement.
//// - Inside an automatic delivery the raise is retried and not counted.
//// - Every connection dying while COMMIT is outstanding is `Uncertain`, and
////   redelivery under the same ID settles it once.
//// - A `runtime.read` commits nothing, so each of these failures, also one at
////   its COMMIT, is retried.

import adversity_support as s
import boundary_faults/sql
import check
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import pog
import shire/codec
import shire/context
import shire/error
import shire/port.{type Port, type Postgres}
import shire/runtime
import shire/telemetry
import shire/workflow

@external(erlang, "delivery_isolation_ffi", "setup")
fn setup() -> Nil

@external(erlang, "delivery_isolation_ffi", "bump")
fn bump(key: String) -> Int

@external(erlang, "delivery_isolation_ffi", "stop")
fn stop_tree(pid: process.Pid) -> Nil

@external(erlang, "boundary_faults_ffi", "install")
fn install() -> Nil

@external(erlang, "boundary_faults_ffi", "arm")
fn arm(point: Point) -> Nil

@external(erlang, "boundary_faults_ffi", "arm_returned")
fn arm_returned(error: Returned) -> Nil

@external(erlang, "boundary_faults_ffi", "outcome")
fn outcome(work: fn() -> a) -> Result(a, String)

@external(erlang, "boundary_faults_ffi", "sever_after")
fn sever_after(ms: Int) -> Nil

type Point {
  Statement
  Commit
  Rollback
  /// ROLLBACK returns that its connection is gone.
  RollbackLost
  /// BEGIN raises.
  Starting
  /// BEGIN takes 200 ms.
  Slow
}

type Returned {
  Closed
  Shutdown
  Idle
}

type App {
  App(
    db: runtime.Store(Postgres),
    step: workflow.Address(String, Nil, Nil),
    bare: workflow.Address(String, Nil, Nil),
    kick: workflow.Address(String, Nil, Nil),
  )
}

/// The state is how many steps the key has made.
fn progress() -> Port(Postgres, String, Int, Nil, Nil) {
  port.postgres(
    load: fn(db, key) {
      use row <- result.map(port.optional(db, sql.steps(_, key)))
      case row {
        Some(row) -> #(row.steps, Nil)
        None -> #(0, Nil)
      }
    },
    save: fn(db, s) {
      port.wrote(db, sql.put_steps(_, s.command, s.after), rows: 1)
    },
  )
}

/// `step(key)` and `bare(key)` run `hook(key)` in their decision, inside the
/// turn's transaction. `kick(key)` sends `step(key)` for the delivery worker.
fn app(pool, hook: fn(String) -> Nil) -> App {
  let ctx = context.rooted("boundary", codec.text) |> context.revision(1)
  let #(ctx, step) =
    workflow.at(
      ctx,
      "step",
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, bare) =
    workflow.at(
      ctx,
      "bare",
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, kick) =
    workflow.at(
      ctx,
      "kick",
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        step,
        progress(),
        decide: fn(_, _, k, _) {
          hook(k)
          workflow.Accept(Nil, Nil)
        },
        evolve: fn(steps, _) { steps + 1 },
        react: fn(_, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        bare,
        port.none(),
        decide: fn(_, _, k, _) {
          hook(k)
          workflow.Accept(Nil, Nil)
        },
        evolve: fn(_, _) { Nil },
        react: fn(_, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        kick,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) { [workflow.send(step, s.command)] },
      ),
    )
    |> context.build
  App(runtime.checked(installed.open(definition, pool)), step, bare, kick)
}

fn once(key: String, act: fn() -> Nil) -> Nil {
  case bump(key) {
    1 -> act()
    _ -> Nil
  }
}

/// How many steps committed, or -1 if the receipts and the port's own table
/// disagree.
fn steps(admin: pog.Connection) -> Int {
  s.scalar_eventually(
    admin,
    "SELECT CASE WHEN receipts = progress THEN receipts ELSE -1 END FROM
      (SELECT count(*) AS receipts FROM boundary.shire_journal WHERE machine='step') a,
      (SELECT coalesce(sum(steps), 0)::bigint AS progress FROM boundary.progress) b",
    20_000,
  )
}

fn bares(admin: pog.Connection) -> Int {
  s.scalar(
    admin,
    "SELECT count(*) FROM boundary.shire_journal WHERE machine='bare'",
  )
}

fn first_try(
  app: App,
  address: workflow.Address(String, Nil, Nil),
  id: String,
) -> Result(Result(runtime.Outcome(Nil, Nil), error.Fault), String) {
  outcome(fn() { runtime.submit(app.db, id, address, id) })
  |> result.map(result.map(_, fn(pair) { pair.1 }))
}

fn settle(app: App, id: String) -> Nil {
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    s.settle_for(
      fn() { runtime.submit(app.db, id, app.step, id) },
      30_000,
      s.Outage,
    )
  Nil
}

/// A statement fails as a lost connection does, with the connection
/// itself still usable, so the rollback succeeds. Nothing was committed:
/// the turn is retried, not surfaced as `Busy` or `Storage("57P01")`.
fn returned_loss(pool, admin: pog.Connection) -> Nil {
  let app =
    app(pool, fn(k) {
      use <- once(k)
      case k {
        "closed" | "closed receipt" -> arm_returned(Closed)
        "idle" | "idle receipt" -> arm_returned(Idle)
        _ -> arm_returned(Shutdown)
      }
    })
  let attempts = [
    #(app.step, "closed"),
    #(app.step, "shutdown"),
    #(app.step, "idle"),
    #(app.bare, "closed receipt"),
    #(app.bare, "shutdown receipt"),
    #(app.bare, "idle receipt"),
  ]
  list.each(attempts, fn(attempt) {
    let #(address, id) = attempt
    case first_try(app, address, id) {
      Ok(Ok(runtime.Accepted(Nil))) -> Nil
      other ->
        panic as {
          "a statement that lost its connection ("
          <> id
          <> ") before COMMIT was retried, got "
          <> string.inspect(other)
        }
    }
  })
  s.check(steps(admin) == 3, "each retried turn committed once")
  s.check(bares(admin) == 3, "each retried receipt committed once")
  io.println(
    "Boundary: a statement failing as a closed connection, a server shutdown or a session ended when idle before COMMIT was retried and committed once",
  )
}

/// A backend terminated for real while its turn is in the decision.
fn terminated(pool, admin: pog.Connection) -> Nil {
  let app =
    app(pool, fn(_) {
      use <- once("terminated")
      s.sql(
        admin,
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = current_database() AND state = 'idle in transaction' AND pid <> pg_backend_pid()",
      )
    })
  case first_try(app, app.step, "x") {
    Ok(Ok(runtime.Accepted(Nil))) -> Nil
    other ->
      panic as {
        "a backend terminated before COMMIT was retried, got "
        <> string.inspect(other)
      }
  }
  s.check(steps(admin) == 1, "committed once")
  io.println(
    "Boundary: a backend terminated mid-turn before COMMIT was retried and committed once",
  )
}

/// The driver raises on a statement before COMMIT: retried, not raised.
fn raise_before_commit(pool, admin: pog.Connection) -> Nil {
  let app = app(pool, fn(k) { once("raise " <> k, fn() { arm(Statement) }) })
  list.each([#(app.step, "x"), #(app.bare, "receipt")], fn(attempt) {
    let #(address, id) = attempt
    case first_try(app, address, id) {
      Ok(Ok(runtime.Accepted(Nil))) -> Nil
      other ->
        panic as {
          "a driver raise before COMMIT was retried, got "
          <> string.inspect(other)
        }
    }
  })
  s.check(steps(admin) == 1, "committed once")
  s.check(bares(admin) == 1, "the receipt committed once")
  io.println(
    "Boundary: a driver raise on a statement before COMMIT was retried, not raised, and committed once",
  )
}

/// The driver raises once COMMIT is sent: Uncertain, not raised, and
/// redelivery under the same ID returns the committed answer.
fn raise_at_commit(pool, admin: pog.Connection) -> Nil {
  let app = app(pool, fn(_) { once("commit", fn() { arm(Commit) }) })
  case first_try(app, app.step, "x") {
    Ok(Error(error.Uncertain)) -> Nil
    other ->
      panic as {
        "a driver raise while COMMIT was outstanding is Uncertain, got "
        <> string.inspect(other)
      }
  }
  settle(app, "x")
  s.check(steps(admin) == 1, "committed once")
  io.println(
    "Boundary: a driver raise while COMMIT was outstanding gave Uncertain; redelivery under the same ID found it committed once",
  )
}

/// The driver raises on BEGIN. That attempt began no transaction, and the time of
/// a BEGIN is part of the wait for a connection.
fn raise_at_begin(pool, admin: pog.Connection) -> Nil {
  let app = app(pool, fn(_) { Nil })
  // The store's own check of the release is over.
  settle(app, "before")
  let events = process.new_subject()
  let watched =
    App(..app, db: installed.observed(app.db, process.send(events, _)))
  let told = fn(point, id) {
    arm(point)
    let assert Ok(Ok(runtime.Accepted(Nil))) = first_try(watched, app.step, id)
      as { "a turn whose BEGIN failed or was slow was accepted: " <> id }
    let assert Ok(telemetry.Called(attempts:, conflicts:, spent:, ..)) =
      process.receive(events, 1000)
    #(attempts, conflicts.connection, spent.connection)
  }
  let #(attempts, lost, _) = told(Starting, "raised")
  s.check(#(attempts, lost) == #(1, 1), "one transaction, one lost connection")
  let #(attempts, lost, waited) = told(Slow, "slow")
  s.check(#(attempts, lost) == #(1, 0), "one transaction")
  s.check(waited >= 200_000, "BEGIN counted as a wait for the connection")
  s.check(steps(admin) == 3, "each committed once")
  io.println(
    "Boundary: a driver raise on BEGIN was retried and counted as no transaction, and the time of a slow BEGIN as the wait for a connection",
  )
}

/// The application raises, and then the ROLLBACK fails: the driver raises, or
/// says that the connection is gone.
fn failed_rollback(pool, admin: pog.Connection) -> Nil {
  let app =
    app(pool, fn(k) {
      use <- once("rollback " <> k)
      case k {
        "raised" -> arm(Rollback)
        _ -> arm(RollbackLost)
      }
      panic as "the application's own"
    })
  list.each(["raised", "returned"], fn(id) {
    case first_try(app, app.step, id) {
      Ok(Ok(runtime.Accepted(Nil))) -> Nil
      other ->
        panic as {
          "a turn whose rollback failed ("
          <> id
          <> ") was retried, got "
          <> string.inspect(other)
        }
    }
  })
  s.check(steps(admin) == 2, "each committed once")
  io.println("Boundary: a turn whose rollback failed was retried")
}

/// The same raise inside an automatic delivery is not a callback failure.
fn raise_in_delivery(pool, admin: pog.Connection) -> Nil {
  let app = app(pool, fn(_) { once("delivery", fn() { arm(Statement) }) })
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(app.db, "k", app.kick, "k")
  let delayed = process.new_subject()
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(
      installed.observed(app.db, fn(event) {
        case event {
          telemetry.Called(call: telemetry.Deliver(..), ending:, ..)
            if ending != telemetry.Accepted
          -> process.send(delayed, ending)
          _ -> Nil
        }
      }),
      duration.milliseconds(10),
    ))
    |> supervisor.start
  s.until(
    fn() { steps(admin) == 1 },
    10_000,
    "the item was delivered after a driver raise",
  )
  process.unlink(tree.pid)
  stop_tree(tree.pid)
  case process.receive(delayed, 0) {
    Error(Nil) -> Nil
    Ok(fault) ->
      panic as {
        "a driver raise inside a delivery was retried within its turn, but the item was delayed with "
        <> string.inspect(fault)
      }
  }
  s.check(
    s.scalar(admin, "SELECT count(*) FROM boundary.shire_pending") == 0,
    "nothing pending",
  )
  io.println(
    "Boundary: a driver raise inside an automatic delivery was retried, not counted, and the item delivered once",
  )
}

/// The same failures in a read: before its own statement and at its COMMIT.
fn reads(pool, _admin: pog.Connection) -> Nil {
  let app = app(pool, fn(_) { Nil })
  settle(app, "x")
  list.each(
    [
      #("raises on a statement", fn() { arm(Statement) }),
      #("raises at COMMIT", fn() { arm(Commit) }),
      #("reports a closed connection", fn() { arm_returned(Closed) }),
      #("reports a shutdown", fn() { arm_returned(Shutdown) }),
    ],
    fn(fault) {
      let #(label, arm) = fault
      let read =
        outcome(fn() {
          use db <- runtime.read(app.db)
          once(label, arm)
          use row <- result.map(port.optional(db, sql.steps(_, "x")))
          option.map(row, fn(row) { row.steps })
        })
      s.check(
        read == Ok(Ok(Some(1))),
        "a read was retried when the driver " <> label,
      )
      s.check(bump(label) == 3, label <> " cost one attempt")
    },
  )
  io.println(
    "Boundary: a read was retried after a driver raise, also at its COMMIT, and after a lost connection",
  )
}

/// Every pool connection dies while COMMIT is outstanding, held open by a
/// deferred trigger: Uncertain, and redelivery settles it once.
fn lost_at_commit(pool, admin: pog.Connection) -> Nil {
  let app = app(pool, fn(_) { once("lost", fn() { sever_after(400) }) })
  s.sql(admin, "CREATE SCHEMA boundary_commit_hooks")
  s.sql(
    admin,
    "CREATE FUNCTION boundary_commit_hooks.slow() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_sleep(1.5); RETURN NEW; END $$",
  )
  s.sql(
    admin,
    "CREATE CONSTRAINT TRIGGER slow AFTER INSERT ON boundary.shire_journal DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION boundary_commit_hooks.slow()",
  )
  case first_try(app, app.step, "x") {
    Ok(Error(error.Uncertain)) -> Nil
    other ->
      panic as {
        "a connection lost while COMMIT was outstanding is Uncertain, got "
        <> string.inspect(other)
      }
  }
  // The answer to a DROP that went through can be lost as well.
  s.sql_eventually(
    admin,
    "DROP TRIGGER IF EXISTS slow ON boundary.shire_journal",
    20_000,
  )
  settle(app, "x")
  s.check(steps(admin) == 1, "settled once")
  io.println(
    "Boundary: every connection lost while COMMIT was outstanding gave Uncertain; redelivery under the same ID settled it once",
  )
}

/// These scenarios leave broken connections in the pool, which a turn gets
/// past by running again. Statements of the test itself use another pool.
pub fn main() -> Nil {
  setup()
  install()
  let pool = check.connect()
  let admin = check.connect()
  use scenario <- list.each([
    returned_loss,
    terminated,
    raise_before_commit,
    raise_at_commit,
    raise_at_begin,
    failed_rollback,
    raise_in_delivery,
    reads,
    lost_at_commit,
  ])
  installed.emptied(admin, "boundary")
  scenario(pool, pog.named_connection(admin))
}
