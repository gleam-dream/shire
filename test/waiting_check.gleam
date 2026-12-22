//// Goes on with the deadlines that `scripts/waiting_seed.gleam` left, when they
//// were strings and the engine was 4: this code upgrades the schema, delivers,
//// cancels and moves them, and replays the receipts of the turns that armed them.

import folio/codec
import folio/context
import folio/internal/moment
import folio/port
import folio/runtime
import folio/workflow
import gleam/io
import gleam/list
import gleam/time/duration
import gleam/time/timestamp
import installed
import timing

pub fn main() -> Nil {
  let ctx = context.rooted("waiting", codec.text) |> context.revision(1)
  let command = codec.pair(codec.text, codec.integer)
  let #(ctx, order) =
    workflow.at(
      ctx,
      "order",
      command:,
      key: fn(c) { c.0 },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, approval) =
    workflow.deadline(ctx, "approval", of: order, to: order)
  let #(ctx, second) = workflow.deadline(ctx, "2: é", of: order, to: order)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        order,
        port.none() |> port.recorded(state: codec.unit, facts: codec.unit),
        decide: fn(_, _, _, now) { workflow.Accept(moment.unix(now), Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, now) {
          case s.command {
            #(_, 0) -> []
            #(_, wait) if wait < 0 -> [
              workflow.disarm(approval),
              workflow.disarm(second),
            ]
            #(id, wait) -> [
              workflow.arm(
                approval,
                #(id, 0),
                due: timestamp.add(now, duration.milliseconds(wait)),
              ),
              workflow.arm(
                second,
                #(id, 0),
                due: timestamp.add(now, duration.milliseconds(wait)),
              ),
            ]
          }
        },
      ),
    )
    |> context.build
  let pool = installed.connect("postgres", fn(c) { c })
  installed.upgrade(pool, "waiting")
  let store = runtime.checked(installed.open(definition, pool))
  list.each(["fires", "cancelled", "moved:é"], fn(id) {
    let assert Ok(runtime.Reproduced) = runtime.replay(store, id)
  })
  let pending = fn(id) {
    let assert Ok(command) = codec.encode(command, #(id, 0))
    installed.number(
      pool,
      "SELECT count(*) FROM waiting.folio_pending WHERE command = '"
        <> command
        <> "'",
    )
  }
  let assert [2, 2, 2] = list.map(["fires", "cancelled", "moved:é"], pending)
  // The receipts of the deliveries are found by the old rule for work IDs.
  let due = timing.ready(store, 2, 2)
  list.each(due, fn(ticket) {
    let assert Ok(#(_, runtime.Recorded("order", runtime.Accepted(_)))) =
      runtime.deliver(store, ticket)
    let assert Ok(runtime.Reproduced) =
      runtime.replay_delivery(store, runtime.id(ticket))
  })
  let assert Ok(#(_, runtime.Accepted(_))) =
    runtime.submit(store, "cancel", order, #("cancelled", -1))
  let before =
    installed.number(pool, "SELECT max(due) FROM waiting.folio_pending")
  let assert Ok(#(_, runtime.Accepted(_))) =
    runtime.submit(store, "move", order, #("moved:é", 7_200_000))
  let assert [0, 0, 2] = list.map(["fires", "cancelled", "moved:é"], pending)
  let after =
    installed.number(pool, "SELECT min(due) FROM waiting.folio_pending")
  let assert True = after > before
  io.println(
    "postgres: deadlines armed as strings were delivered, cancelled and moved",
  )
}
