//// How the delivery worker treats an outlet receiver that keeps failing.
//// A receiver that asks to be called later (busy, a lost connection)
//// postpones the item with a growing delay and never quarantines it; a
//// rejection (a missing privilege) is counted and quarantined after three
//// attempts.

import check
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

fn receive(kind: String) -> Result(Nil, error.Declined) {
  let calls = bump(kind)
  case kind {
    "busy" -> Error(error.RetryLater("busy"))
    "connection" -> Error(error.RetryLater("connection lost"))
    "privilege" -> Error(error.Rejected("permission denied"))
    _ ->
      case calls <= 2 {
        True -> Error(error.RetryLater("busy"))
        False -> Ok(Nil)
      }
  }
}

pub fn main() {
  setup()
  let pool = check.connect()
  let ctx = context.rooted("delivery_faults", codec.text)
  let #(ctx, out) = workflow.outlet(ctx, "out", codec.text)
  let #(ctx, emit) =
    workflow.at(
      ctx,
      "emit",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, emitted) = storage.table(ctx, "emitted", codec.text, codec.boolean)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        emit,
        storage.value(emitted, fn(k) { k }, False),
        decide: fn(_, _, k, _) { workflow.Accept(Nil, k) },
        evolve: fn(_, _) { True },
        react: fn(_, k, _) { [workflow.publish(out, k)] },
      ),
    )
    |> context.build
  let assert Ok(Nil) = runtime.migrate(definition, pool)
  let assert Ok(store) = runtime.open(definition, pool)
  let assert Ok(store) =
    runtime.connect(store, out, fn(_, kind, _) { receive(kind) })
  let kinds = ["busy", "connection", "privilege", "flaky"]
  list.each(kinds, fn(kind) {
    let assert Ok(#(_, runtime.Accepted(Nil))) =
      runtime.submit(store, kind, emit, kind)
  })
  let assert Ok(runner) = runtime.start(store, 10)
  process.sleep(1500)
  let assert Ok(Nil) = runtime.stop(runner.data)

  let busy = count("busy")
  let connection = count("connection")
  // At a 10 ms poll an undeferred item would be retried about 150 times.
  let assert True = busy >= 3 && busy <= 20
  let assert True = connection >= 3 && connection <= 20
  let assert 3 = count("privilege")
  let assert 3 = count("flaky")
  let assert Ok([
    runtime.Quarantined(failures: 3, reason: "rejected permission denied", ..),
  ]) = runtime.quarantined(store, 10)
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
