//// Leaves deadlines that wait, by the last commit with engine 4, in which a
//// deadline was a string. `scripts/check` copies this into the tree of that commit and runs it
//// there. `test/waiting_check.gleam` declares the same contract and goes on
//// with what this left. Keep the names and codecs of the two the same.

import folio/codec
import folio/context
import folio/port
import folio/runtime
import folio/workflow
import gleam/io
import gleam/list
import installed

pub fn main() -> Nil {
  let ctx = context.rooted("waiting", codec.text) |> context.revision(1)
  let #(ctx, order) =
    workflow.at(
      ctx,
      "order",
      key: fn(c: #(String, Int)) { c.0 },
      command: codec.pair(codec.text, codec.integer),
      answer: codec.integer,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        order,
        port.none() |> port.recorded(state: codec.unit, facts: codec.unit),
        decide: fn(_, _, _, now) { workflow.Accept(now, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, now) {
          case s.command {
            #(_, 0) -> []
            #(_, wait) if wait < 0 -> [
              workflow.disarm("approval"),
              workflow.disarm("2: é"),
            ]
            #(id, wait) -> [
              workflow.arm(order, #(id, 0), slot: "approval", due: now + wait),
              workflow.arm(order, #(id, 0), slot: "2: é", due: now + wait),
            ]
          }
        },
      ),
    )
    |> context.build
  let pool = installed.connect("postgres", fn(c) { c })
  installed.new(pool, "waiting", 1, [])
  let store = installed.open(definition, pool)
  use #(id, wait) <- list.each([
    #("fires", 1),
    #("cancelled", 3_600_000),
    #("moved:é", 3_600_000),
  ])
  let assert Ok(#(_, runtime.Accepted(_))) =
    runtime.submit(store, id, order, #(id, wait))
  io.println("ca45e29 left two deadlines of the order " <> id)
}
