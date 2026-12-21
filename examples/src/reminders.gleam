//// A public-API consumer. A scheduled review resumes as a new turn.

import folio
import folio/codec
import folio/context
import folio/runtime
import folio/storage
import folio/workflow
import gleam/option

pub fn app(name: String) {
  let #(definition, start, read, _) = build(name, False)
  #(definition, start, read)
}

// Add two workflows without modifying the original contracts. Reset hands
// work to recount, which an older definition cannot deliver.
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
  let reset =
    workflow.at(ctx, "reset", fn(id) { id }, codec.text, codec.unit, codec.unit)
  let recount =
    workflow.at(
      ctx,
      "recount",
      fn(id) { id },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let builder = case add_workflow {
    False -> base
    True ->
      base
      |> context.workflow(
        workflow.define(
          reset,
          storage.value(count, fn(id) { id }, 0),
          decide: fn(_, _, id, _) { folio.Accept(Nil, id) },
          evolve: fn(_, _) { 0 },
          react: fn(_, id, _) { [workflow.send(recount, id)] },
        ),
      )
      |> context.workflow(
        workflow.define(
          recount,
          storage.value(count, fn(id) { id }, 0),
          decide: fn(_, _, _, _) { folio.Accept(Nil, Nil) },
          evolve: fn(n, _) { n },
          react: fn(_, _, _) { [] },
        ),
      )
  }
  let assert Ok(definition) = context.build(builder)
  #(definition, start, storage.read(count), reset)
}

pub fn main() -> Nil {
  let #(definition, start, read) = app("reminders")
  let s = runtime.memory(definition)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "first", start, "one")
  let assert Ok(s) = runtime.at(s, 1)
  let assert Ok(#(s, folio.Refused("already scheduled"))) =
    runtime.submit(s, "second", start, "one")
  let assert Ok(s) = runtime.at(s, 9)
  let assert Ok([]) = runtime.ready(s, 10)
  let assert Ok(s) = runtime.at(s, 10)
  let assert Ok([w]) = runtime.ready(s, 10)
  let assert Ok(#(s, folio.Delivered("reminder", folio.Accepted("1")))) =
    runtime.deliver(s, w)
  let assert Ok(s) = runtime.at(s, 11)
  let assert Ok(#(s, folio.Delivered("reminder", folio.Accepted("1")))) =
    runtime.deliver(s, w)
  let assert Ok(option.Some(1)) = runtime.inspect(s, read("one"))
  Nil
}
