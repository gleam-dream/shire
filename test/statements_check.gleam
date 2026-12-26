//// How many statements a turn sends, run by `postgres_check`. Each is a round
//// trip to the server, which a turn over a network pays for one by one while it
//// holds its place and its connection. So one more has to be meant.

import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import installed
import pog
import shire/codec
import shire/context
import shire/port
import shire/runtime.{Accepted}
import shire/workflow

/// The start of each statement that this process sends to the driver meanwhile.
@external(erlang, "shire_test_ffi", "statements")
fn statements(work: fn() -> a) -> #(a, List(String))

pub fn run(name: process.Name(pog.Message)) -> Nil {
  installed.new(name, "spoken", 1, [])
  let ctx = context.new("spoken") |> context.revision(1)
  let #(ctx, note) =
    workflow.apart(
      ctx,
      "note",
      identity: codec.text,
      command: codec.text,
      key: fn(n) { n },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let rules =
    workflow.define(
      note,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(_, _) { [] },
    )
  let assert Ok(definition) = ctx |> context.workflow(rules) |> context.build
  let store = installed.open(definition, name)
  let submit = fn(id) { runtime.submit(store, id, note, id) }
  // The driver asks once what a statement takes.
  let assert Ok(#(_, Accepted(Nil))) = submit("first")
  let #(outcome, sent) = statements(fn() { submit("second") })
  let assert Ok(#(_, Accepted(Nil))) = outcome
  // The transaction, its limits, the release with the receipt, the claim, the
  // new receipt, and the end.
  let assert [begin, _limits, _fence, _claim, _receipt, "COMMIT"] = sent
    as string.inspect(sent)
  let assert "BEGIN ISOLATION LEVEL SERIALIZABLE, READ WRITE" = begin
  // A repeat reads the receipt and writes nothing.
  let #(outcome, again) = statements(fn() { submit("second") })
  let assert Ok(#(_, Accepted(Nil))) = outcome
  let assert 4 = list.length(again) as string.inspect(again)
  io.println(
    "postgres: a turn without a port sent "
    <> int.to_string(list.length(sent))
    <> " statements, and its repeat "
    <> int.to_string(list.length(again)),
  )
}
