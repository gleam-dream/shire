//// A public-API consumer. A scheduled review resumes as a new turn.

import folio
import folio/codec
import folio/context
import folio/runtime
import folio/storage
import folio/workflow
import gleam/option

pub fn app(name: String) {
  build(name, False)
}

// Add a third address without modifying the two original contracts.
pub fn expanded(name: String) {
  build(name, True)
}

fn build(name: String, add_workflow: Bool) {
  let ctx = context.rooted(name, codec.text)
  let count = storage.table(ctx, "counts", codec.text, codec.integer)
  let reminder =
    workflow.at(
      ctx,
      "reminder",
      fn(id) { id },
      codec.text,
      codec.integer,
      codec.unit,
    )
  let start =
    workflow.at(ctx, "start", fn(id) { id }, codec.text, codec.unit, codec.text)
  let posted = storage.table(ctx, "started", codec.text, codec.boolean)
  let schedule =
    workflow.define(
      start,
      storage.value(posted, fn(id) { id }, False),
      decide: fn(active, _, id, _) {
        case active {
          True -> folio.Refuse("already scheduled")
          False -> folio.Accept(Nil, id)
        }
      },
      evolve: fn(_, _) { True },
      react: fn(_, id, t) { [workflow.arm("review", t + 10, reminder, id)] },
    )
  let notify =
    workflow.define(
      reminder,
      storage.value(count, fn(id) { id }, 0),
      decide: fn(n, _, _, _) { folio.Accept(n + 1, 1) },
      evolve: fn(n, d) { n + d },
      react: fn(_, _, _) { [] },
    )
  let base =
    ctx
    |> context.storage([storage.define(posted), storage.define(count)])
    |> context.workflow(schedule)
    |> context.workflow(notify)
  let builder = case add_workflow {
    False -> base
    True -> {
      let reset =
        workflow.at(
          ctx,
          "reset",
          fn(id) { id },
          codec.text,
          codec.unit,
          codec.unit,
        )
      context.workflow(
        base,
        workflow.define(
          reset,
          storage.value(count, fn(id) { id }, 0),
          decide: fn(_, _, _, _) { folio.Accept(Nil, Nil) },
          evolve: fn(_, _) { 0 },
          react: fn(_, _, _) { [] },
        ),
      )
    }
  }
  let assert Ok(definition) = context.build(builder)
  #(definition, start, storage.read(count))
}

pub fn main() -> Nil {
  let #(definition, start, read) = app("reminders")
  let s = runtime.memory(definition)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "first", 0, start, "one")
  let assert Ok(#(s, folio.Refused("already scheduled"))) =
    runtime.submit(s, "second", 1, start, "one")
  let assert Ok([]) = runtime.ready(s, 9, 10)
  let assert Ok([w]) = runtime.ready(s, 10, 10)
  let assert Ok(s) = runtime.deliver(s, w, 10)
  let assert Ok(s) = runtime.deliver(s, w, 11)
  let assert Ok(option.Some(1)) = runtime.inspect(s, read("one"))
  Nil
}
