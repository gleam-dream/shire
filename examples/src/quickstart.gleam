//// The smallest context: one workflow in memory, over a map of the
//// application's own.

import folio/codec
import folio/context
import folio/port
import folio/runtime
import folio/workflow
import gleam/dict.{type Dict}
import gleam/result

pub fn main() -> Nil {
  let ctx = context.rooted("warehouse", codec.text)
  let #(ctx, receive) =
    workflow.at(
      ctx,
      "receive",
      key: fn(sku) { sku },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let receiving =
    workflow.define(
      receive,
      port.memory(
        load: fn(stock: Dict(String, Int), sku) {
          #(dict.get(stock, sku) |> result.unwrap(0), Nil)
        },
        save: fn(stock, s) { dict.insert(stock, s.command, s.after) },
      ),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
      evolve: fn(n, delta) { n + delta },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(program) = ctx |> context.workflow(receiving) |> context.build
  let first = runtime.checked(runtime.memory(program, dict.new()))
  let assert Ok(#(next, runtime.Accepted(1))) =
    runtime.submit(first, "id", receive, "shoe")
  let assert Ok(#(last, runtime.Accepted(1))) =
    runtime.submit(next, "id", receive, "shoe")
  let assert True = runtime.data(last) == dict.from_list([#("shoe", 1)])
  Nil
}
