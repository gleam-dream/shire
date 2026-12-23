//// The smallest context: one workflow in memory, over a map of the
//// application's own.

import gleam/dict.{type Dict}
import gleam/result
import shire/codec
import shire/context
import shire/port
import shire/runtime
import shire/workflow

pub fn main() -> Nil {
  let ctx = context.rooted("warehouse", codec.text)
  let #(ctx, receive) =
    workflow.at(
      ctx,
      "receive",
      command: codec.text,
      key: fn(sku) { sku },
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
      react: fn(_, _) { [] },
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
