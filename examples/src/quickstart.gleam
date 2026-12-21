import folio/codec
import folio/context
import folio/data
import folio/runtime
import folio/storage
import folio/workflow

pub fn main() -> Nil {
  let ctx = context.rooted("warehouse", codec.text)
  let #(ctx, stock) = storage.table(ctx, "stock", codec.text, codec.integer)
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
      storage.value(stock, fn(sku) { sku }, 0),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
      evolve: fn(n, delta) { n + delta },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(program) = ctx |> context.workflow(receiving) |> context.build
  let first = runtime.memory(program, Nil)
  let assert Ok(#(next, runtime.Accepted(1))) =
    runtime.submit(first, "id", receive, "shoe")
  let assert Ok(#(last, runtime.Accepted(1))) =
    runtime.submit(next, "id", receive, "shoe")
  let assert Ok([#("shoe", 1)]) = runtime.inspect(last, data.all(stock))
  Nil
}
