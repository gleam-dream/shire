//// Seeds, on the last release before Folio wrote migration files, a turn that
//// owed its answer: the contract of `test/owing.gleam` in that commit's API.
//// `scripts/migrations` copies this module into its tree. `owed_check` settles
//// what it owes once the installation is adopted.

import folio/codec
import folio/context
import folio/runtime
import folio/storage
import folio/workflow
import gleam/io
import installed
import postgres_check

pub fn main() -> Nil {
  let ctx = context.new("office")
  let #(ctx, status) = storage.table(ctx, "status", codec.text, codec.text)
  let open =
    codec.variant("open", codec.pair(codec.text, codec.integer), fn(p) { p })
  let #(ctx, cases) =
    workflow.apart(
      ctx,
      "cases",
      identity: codec.text,
      key: fn(c: #(String, Int)) { c.0 },
      command: codec.variants([codec.case_of(open)], codec.tag(open, _)),
      answer: codec.text,
      refusal: codec.text,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        cases,
        storage.value(status, fn(c: #(String, Int)) { c.0 }, "none"),
        decide: fn(_, _, _, _) { workflow.Owe("open") },
        evolve: fn(_, status) { status },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.build
  let assert Ok(s) = installed.store(definition, postgres_check.connect())
  let assert Ok(#(_, runtime.Owed)) =
    runtime.submit(s, "owed", cases, #("old", 10))
  io.println("125af44 owed an answer")
}
