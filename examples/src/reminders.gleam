//// A public-API consumer. A scheduled review resumes as a new turn.

import folio/codec
import folio/context
import folio/data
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
  let #(ctx, count) = storage.table(ctx, "counts", codec.text, codec.integer)
  let #(ctx, reminder) =
    workflow.at(
      ctx,
      "reminder",
      key: fn(id) { id },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, start) =
    workflow.at(
      ctx,
      "start",
      key: fn(id) { id },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, posted) = storage.table(ctx, "started", codec.text, codec.boolean)
  let schedule =
    workflow.define(
      start,
      storage.value(posted, fn(id) { id }, False),
      decide: fn(active, _, id, _) {
        case active {
          True -> workflow.Refuse("already scheduled")
          False -> workflow.Accept(Nil, id)
        }
      },
      evolve: fn(_, _) { True },
      react: fn(_, id, t) {
        [workflow.arm(reminder, id, slot: "review", due: t + 10)]
      },
    )
  let notify =
    workflow.define(
      reminder,
      storage.value(count, fn(id) { id }, 0),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
      evolve: fn(n, d) { n + d },
      react: fn(_, _, _) { [] },
    )
  let base =
    ctx
    |> context.workflow(schedule)
    |> context.workflow(notify)
  // Declared on a builder derived from `base`: the original definition
  // leaves them out.
  let #(expanded, reset) =
    workflow.at(
      base,
      "reset",
      key: fn(id) { id },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(expanded, recount) =
    workflow.at(
      expanded,
      "recount",
      key: fn(id) { id },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let builder = case add_workflow {
    False -> base
    True ->
      expanded
      |> context.workflow(
        workflow.define(
          reset,
          storage.value(count, fn(id) { id }, 0),
          decide: fn(_, _, id, _) { workflow.Accept(Nil, id) },
          evolve: fn(_, _) { 0 },
          react: fn(_, id, _) { [workflow.send(recount, id)] },
        ),
      )
      |> context.workflow(
        workflow.define(
          recount,
          storage.value(count, fn(id) { id }, 0),
          decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
          evolve: fn(n, _) { n },
          react: fn(_, _, _) { [] },
        ),
      )
  }
  let assert Ok(definition) = context.build(builder)
  #(definition, start, data.reader(count), reset)
}

pub fn main() -> Nil {
  let #(definition, start, read) = app("reminders")
  let s = runtime.memory(definition, Nil)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "first", start, "one")
  let assert Ok(s) = runtime.at(s, 1)
  let assert Ok(#(s, runtime.Refused("already scheduled"))) =
    runtime.submit(s, "second", start, "one")
  let assert Ok(s) = runtime.at(s, 9)
  let assert Ok([]) = runtime.ready(s, 10)
  let assert Ok(s) = runtime.at(s, 10)
  let assert Ok([w]) = runtime.ready(s, 10)
  let assert Ok(#(s, runtime.Recorded("reminder", runtime.Accepted("1")))) =
    runtime.deliver(s, w)
  let assert Ok(s) = runtime.at(s, 11)
  let assert Ok(#(s, runtime.Recorded("reminder", runtime.Accepted("1")))) =
    runtime.deliver(s, w)
  let assert Ok(option.Some(1)) = runtime.inspect(s, read("one"))
  Nil
}
