//// How the delivery worker treats an outlet receiver that keeps failing.
//// A receiver that asks to be called later (busy, a lost connection)
//// postpones the item with a growing delay and never quarantines it; a
//// rejection (a missing privilege) is counted and quarantined after three
//// attempts.

import adversity_support as s
import check
import gleam/int
import gleam/io
import gleam/list
import gleam/time/duration
import installed
import pog
import shire/codec
import shire/context
import shire/error
import shire/port
import shire/runtime
import shire/workflow

@external(erlang, "delivery_faults_ffi", "setup")
fn setup() -> Nil

@external(erlang, "delivery_faults_ffi", "bump")
fn bump(key: String) -> Int

@external(erlang, "delivery_faults_ffi", "count")
fn count(key: String) -> Int

@external(erlang, "delivery_faults_ffi", "times")
fn times(key: String) -> List(Int)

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
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        emit,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) { [workflow.publish(out, s.command)] },
      ),
    )
    |> context.build
  let store = runtime.checked(installed.open(definition, pool))
  let assert Ok(store) =
    runtime.connect(
      store,
      out,
      one_at_a_time_by: fn(_) { "" },
      to: fn(_, kind, _) { receive(kind) },
    )
  let kinds = ["busy", "connection", "privilege", "flaky"]
  list.each(kinds, fn(kind) {
    let assert Ok(#(_, runtime.Accepted(Nil))) =
      runtime.submit(store, kind, emit, kind)
  })
  let assert Ok(runner) = runtime.start(store, duration.milliseconds(10))
  s.until(
    fn() {
      count("busy") >= 8
      && count("connection") >= 8
      && case runtime.backlog(store) {
        Ok(runtime.Backlog(pending: 3, paused: 1, ..)) -> True
        _ -> False
      }
    },
    30_000,
    "each receiver called as often as it takes",
  )
  let assert Ok(Nil) = runtime.stop(runner.data)

  list.each(["busy", "connection"], fn(kind) { deferred(times(kind), kind) })
  // Nor is an item put off for longer than that.
  let assert 2 =
    s.scalar(
      pog.named_connection(pool),
      "SELECT count(*) FROM delivery_faults.shire_pending,
        (SELECT extract(epoch FROM clock_timestamp()) * 1000 AS now) AS clock
      WHERE NOT paused AND available <= now + greatest((now - due) / 4, 100)",
    )
  let assert 3 = count("privilege")
  let assert 3 = count("flaky")
  let assert Ok([
    runtime.Quarantined(failures: 3, reason: "rejected permission denied", ..),
  ]) = runtime.quarantined(store, 10)
  let assert Ok(runtime.Backlog(pending: 3, paused: 1, ..)) =
    runtime.backlog(store)
  io.println(
    "Delivery faults: a busy receiver was called "
    <> int.to_string(count("busy"))
    <> " times and a disconnected one "
    <> int.to_string(count("connection"))
    <> ", each after a growing delay and without quarantine; a missing privilege was quarantined after 3; a flaky receiver delivered on its third call",
  )
}

/// The worker polls every 10 ms, but calls an item again only after 100 ms, or
/// a quarter of the time that it is late if that is more. A slow machine makes
/// a delay longer and never shorter, so this holds at any pace. The database
/// and this program each round their clock to a millisecond.
fn deferred(calls: List(Int), kind: String) -> Nil {
  let assert [first, ..] = calls
  use #(call, next) <- list.each(list.window_by_2(calls))
  let least = int.max(100, { call - first } / 4)
  let assert True = next - call >= least - 2
    as {
      kind
      <> " was called again after "
      <> int.to_string(next - call)
      <> " ms, not "
      <> int.to_string(least)
    }
}
