//// How the delivery worker treats an outlet receiver that keeps failing.
//// A transient fault (Busy, a lost connection) postpones the item with a
//// growing delay and never quarantines it; a fault that repeats by nature
//// (a missing privilege) is counted and quarantined after three attempts.

import check
import folio
import folio/codec
import folio/context
import folio/error
import folio/runtime
import folio/storage
import folio/workflow
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list

@external(erlang, "delivery_faults_ffi", "setup")
fn setup() -> Nil

@external(erlang, "delivery_faults_ffi", "bump")
fn bump(key: String) -> Int

@external(erlang, "delivery_faults_ffi", "count")
fn count(key: String) -> Int

fn receive(kind: String) -> Result(Nil, error.Fault) {
  let calls = bump(kind)
  case kind {
    "busy" -> Error(error.Busy)
    "connection" -> Error(error.Storage("08006"))
    "privilege" -> Error(error.Storage("42501"))
    _ ->
      case calls <= 2 {
        True -> Error(error.Busy)
        False -> Ok(Nil)
      }
  }
}

pub fn main() {
  setup()
  let pool = check.connect()
  let ctx = context.rooted("delivery_faults", codec.text)
  let out = workflow.outlet(ctx, "out", codec.text)
  let emit =
    workflow.at(ctx, "emit", fn(k) { k }, codec.text, codec.unit, codec.unit)
  let emitted = storage.table(ctx, "emitted", codec.text, codec.boolean)
  let assert Ok(definition) =
    ctx
    |> context.storage([storage.define(emitted)])
    |> context.workflow(
      workflow.define(
        emit,
        storage.value(emitted, fn(k) { k }, False),
        decide: fn(_, _, k, _) { folio.Accept(Nil, k) },
        evolve: fn(_, _) { True },
        react: fn(_, k, _) { [workflow.publish(out, k)] },
      ),
    )
    |> context.outlet(out)
    |> context.build
  let assert Ok(Nil) = runtime.migrate(definition, pool)
  let assert Ok(store) = runtime.open(definition, pool)
  let assert Ok(store) =
    runtime.connect(store, out, fn(_, kind, _) { receive(kind) })
  let kinds = ["busy", "connection", "privilege", "flaky"]
  list.each(kinds, fn(kind) {
    let assert Ok(now) = runtime.now(store)
    let assert Ok(#(_, folio.Accepted(Nil))) =
      runtime.submit(store, kind, now, emit, kind)
  })
  let assert Ok(runner) = runtime.start(store, 10)
  process.sleep(1500)
  let assert Ok(Nil) = runtime.stop(runner)

  let busy = count("busy")
  let connection = count("connection")
  // At a 10 ms poll an undeferred item would be retried about 150 times.
  let assert True = busy >= 3 && busy <= 20
  let assert True = connection >= 3 && connection <= 20
  let assert 3 = count("privilege")
  let assert 3 = count("flaky")
  let assert Ok([runtime.Quarantined(failures: 3, reason: "storage 42501", ..)]) =
    runtime.quarantined(store, 10)
  let assert Ok(runtime.Backlog(pending: 3, paused: 1, ..)) =
    runtime.backlog(store)
  io.println(
    "Delivery faults: a busy receiver was called "
    <> int.to_string(busy)
    <> " times and a disconnected one "
    <> int.to_string(connection)
    <> " in 1.5 s without quarantine; a missing privilege was quarantined after 3; a flaky receiver delivered on its third call",
  )
}
