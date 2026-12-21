//// Faults at the transaction boundary (review R12).
////
//// One rule decides what a failed attempt means. A failure before COMMIT
//// is sent, returned or raised by the driver, committed nothing: the
//// attempt is retried within the budget, then `Busy`. A failure while
//// COMMIT is outstanding is `Uncertain`. No driver exception reaches the
//// caller, and none counts as a `callback` failure of a delivered item.
////
//// - A statement that fails as a lost connection or a server shutdown,
////   before COMMIT, is retried; so is a backend terminated for real.
//// - The driver raising on a statement (pog 4.1 raises for error shapes it
////   cannot convert, such as `einval`) is retried, not raised. The raise is
////   injected by `boundary_faults_ffi`, which wraps `pog_ffi` in this VM.
//// - The driver raising once COMMIT is sent is `Uncertain`, not raised.
//// - Inside an automatic delivery the raise is retried and not counted.
//// - Every connection dying while COMMIT is outstanding is `Uncertain`, and
////   redelivery under the same ID settles it once.

import adversity_support as s
import check
import folio/codec
import folio/context
import folio/error
import folio/port
import folio/runtime
import folio/storage
import folio/workflow
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import pog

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
}

type Returned {
  Closed
  Shutdown
}

type App(mode) {
  App(
    db: runtime.Store(port.Postgres),
    step: workflow.Address(String, Nil, Nil),
    kick: workflow.Address(String, Nil, Nil),
  )
}

/// `step(key)` runs `hook(key)` in its decision, inside the turn's
/// transaction. `kick(key)` sends `step(key)` for the delivery worker.
fn app(pool, schema: String, hook: fn(String) -> Nil) -> App(mode) {
  let ctx = context.rooted(schema, codec.text)
  let #(ctx, step) =
    workflow.at(
      ctx,
      "step",
      key: fn(k: String) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, kick) =
    workflow.at(
      ctx,
      "kick",
      key: fn(k: String) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, stepped) = storage.table(ctx, "stepped", codec.text, codec.boolean)
  let #(ctx, kicked) = storage.table(ctx, "kicked", codec.text, codec.boolean)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        step,
        storage.value(stepped, fn(k: String) { k }, False),
        decide: fn(_, _, k, _) {
          hook(k)
          workflow.Accept(Nil, k)
        },
        evolve: fn(_, _) { True },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        kick,
        storage.value(kicked, fn(k: String) { k }, False),
        decide: fn(_, _, k, _) { workflow.Accept(Nil, k) },
        evolve: fn(_, _) { True },
        react: fn(_, k: String, _) { [workflow.send(step, k)] },
      ),
    )
    |> context.build
  let assert Ok(Nil) = runtime.migrate(definition, pool)
  let assert Ok(db) = runtime.open(definition, pool)
  App(db, step, kick)
}

fn once(key: String, act: fn() -> Nil) -> Nil {
  case bump(key) {
    1 -> act()
    _ -> Nil
  }
}

fn steps(admin: pog.Connection, schema: String) -> Int {
  s.scalar_eventually(
    admin,
    "SELECT count(*) FROM " <> schema <> ".folio_journal WHERE machine='step'",
    20_000,
  )
}

fn first_try(
  app: App(mode),
  id: String,
) -> Result(Result(runtime.Outcome(Nil, Nil), error.Fault), String) {
  outcome(fn() { runtime.submit(app.db, id, app.step, id) })
  |> result.map(result.map(_, fn(pair) { pair.1 }))
}

fn settle(app: App(mode), id: String) -> Nil {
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
  let schema = "boundary_returned"
  let app =
    app(pool, schema, fn(k) {
      case k {
        "closed" -> once("closed", fn() { arm_returned(Closed) })
        _ -> once("shutdown", fn() { arm_returned(Shutdown) })
      }
    })
  list.each(["closed", "shutdown"], fn(id) {
    case first_try(app, id) {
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
  s.check(steps(admin, schema) == 2, "each retried turn committed once")
  io.println(
    "Boundary: a statement failing as a closed connection or a server shutdown before COMMIT was retried and committed once",
  )
}

/// A backend terminated for real while its turn is in the decision.
fn terminated(pool, admin: pog.Connection) -> Nil {
  let schema = "boundary_terminated"
  let app =
    app(pool, schema, fn(_) {
      use <- once("terminated")
      s.sql(
        admin,
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = current_database() AND state = 'idle in transaction' AND pid <> pg_backend_pid()",
      )
    })
  case first_try(app, "x") {
    Ok(Ok(runtime.Accepted(Nil))) -> Nil
    other ->
      panic as {
        "a backend terminated before COMMIT was retried, got "
        <> string.inspect(other)
      }
  }
  s.check(steps(admin, schema) == 1, "committed once")
  io.println(
    "Boundary: a backend terminated mid-turn before COMMIT was retried and committed once",
  )
}

/// The driver raises on a statement before COMMIT: retried, not raised.
fn raise_before_commit(pool, admin: pog.Connection) -> Nil {
  let schema = "boundary_raise"
  let app = app(pool, schema, fn(_) { once("raise", fn() { arm(Statement) }) })
  case first_try(app, "x") {
    Ok(Ok(runtime.Accepted(Nil))) -> Nil
    other ->
      panic as {
        "a driver raise before COMMIT was retried, got "
        <> string.inspect(other)
      }
  }
  s.check(steps(admin, schema) == 1, "committed once")
  io.println(
    "Boundary: a driver raise on a statement before COMMIT was retried, not raised, and committed once",
  )
}

/// The driver raises once COMMIT is sent: Uncertain, not raised, and
/// redelivery under the same ID returns the committed answer.
fn raise_at_commit(pool, admin: pog.Connection) -> Nil {
  let schema = "boundary_raise_commit"
  let app = app(pool, schema, fn(_) { once("commit", fn() { arm(Commit) }) })
  case first_try(app, "x") {
    Ok(Error(error.Uncertain)) -> Nil
    other ->
      panic as {
        "a driver raise while COMMIT was outstanding is Uncertain, got "
        <> string.inspect(other)
      }
  }
  settle(app, "x")
  s.check(steps(admin, schema) == 1, "committed once")
  io.println(
    "Boundary: a driver raise while COMMIT was outstanding gave Uncertain; redelivery under the same ID found it committed once",
  )
}

/// The same raise inside an automatic delivery is not a callback failure.
fn raise_in_delivery(pool, admin: pog.Connection) -> Nil {
  let schema = "boundary_delivery"
  let app =
    app(pool, schema, fn(_) { once("delivery", fn() { arm(Statement) }) })
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(app.db, "k", app.kick, "k")
  let delayed = process.new_subject()
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(
      runtime.supervised(app.db, 10, fn(event) {
        case event {
          runtime.Delayed(fault: fault, ..) -> process.send(delayed, fault)
          _ -> Nil
        }
      }),
    )
    |> supervisor.start
  s.until(
    fn() { steps(admin, schema) == 1 },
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
    s.scalar(admin, "SELECT count(*) FROM " <> schema <> ".folio_pending") == 0,
    "nothing pending",
  )
  io.println(
    "Boundary: a driver raise inside an automatic delivery was retried, not counted, and the item delivered once",
  )
}

/// Every pool connection dies while COMMIT is outstanding, held open by a
/// deferred trigger: Uncertain, and redelivery settles it once.
fn lost_at_commit(pool, admin: pog.Connection) -> Nil {
  let schema = "boundary_commit"
  let app = app(pool, schema, fn(_) { once("lost", fn() { sever_after(400) }) })
  s.sql(admin, "CREATE SCHEMA boundary_commit_hooks")
  s.sql(
    admin,
    "CREATE FUNCTION boundary_commit_hooks.slow() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_sleep(1.5); RETURN NEW; END $$",
  )
  s.sql(
    admin,
    "CREATE CONSTRAINT TRIGGER slow AFTER INSERT ON "
      <> schema
      <> ".folio_journal DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION boundary_commit_hooks.slow()",
  )
  case first_try(app, "x") {
    Ok(Error(error.Uncertain)) -> Nil
    other ->
      panic as {
        "a connection lost while COMMIT was outstanding is Uncertain, got "
        <> string.inspect(other)
      }
  }
  s.sql_eventually(
    admin,
    "DROP TRIGGER slow ON " <> schema <> ".folio_journal",
    20_000,
  )
  settle(app, "x")
  s.check(steps(admin, schema) == 1, "settled once")
  io.println(
    "Boundary: every connection lost while COMMIT was outstanding gave Uncertain; redelivery under the same ID settled it once",
  )
}

pub fn main() -> Nil {
  setup()
  install()
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  returned_loss(pool, admin)
  terminated(pool, admin)
  raise_before_commit(pool, admin)
  raise_at_commit(pool, admin)
  raise_in_delivery(pool, admin)
  lost_at_commit(pool, admin)
}
