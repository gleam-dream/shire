//// One context with a mapped workflow beside one over a written port: `note`
//// counts a note in a declared table and sends an `add`, which has a port.

import folio/codec
import folio/context
import folio/data
import folio/port.{type Port}
import folio/runtime.{Accepted}
import folio/storage
import folio/workflow.{type Address}

pub type Mixed(mode) {
  Mixed(
    definition: context.Definition(mode),
    note: Address(String, Nil, Nil),
    notes: storage.Table(storage.Whole(storage.Keyed), String, Int),
  )
}

pub fn new(add_port: Port(mode, String, Int, Nil, Nil)) -> Mixed(mode) {
  let #(ctx, notes) =
    storage.table(context.new("mixed"), "notes", codec.text, codec.integer)
  let address = fn(ctx, name) {
    workflow.apart(
      ctx,
      name,
      identity: codec.text,
      key: fn(c) { c },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  }
  let #(ctx, add) = address(ctx, "add")
  let #(ctx, note) = address(ctx, "note")
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        add,
        add_port,
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(n, _) { n + 1 },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        note,
        storage.value(notes, fn(c) { c }, 0),
        decide: fn(_, _, c, _) { workflow.Accept(Nil, c) },
        evolve: fn(n, _) { n + 1 },
        react: fn(_, c, _) { [workflow.send(add, c)] },
      ),
    )
    |> context.build
  Mixed(definition, note, notes)
}

/// A mapped turn's effect is a turn of the written port.
pub fn scenario(s: runtime.Store(m), app: Mixed(m)) -> runtime.Store(m) {
  let s = runtime.checked(s)
  let assert Ok(#(s, Accepted(Nil))) = runtime.submit(s, "note", app.note, "b")
  let assert Ok([#("b", 1)]) = runtime.inspect(s, data.all(app.notes))
  let assert Ok([sent]) = runtime.ready(s, 1)
  let assert Ok(#(s, runtime.Recorded("add", Accepted("")))) =
    runtime.deliver(s, sent)
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "note")
  s
}
