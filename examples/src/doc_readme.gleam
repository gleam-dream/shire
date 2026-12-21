//// The README's first example, kept executable. `main` runs the memory part,
//// then the PostgreSQL part against the disposable cluster that
//// `scripts/check` starts (FOLIO_SOCKET).

import check
import folio
import folio/codec
import folio/context
import folio/runtime
import folio/storage
import folio/workflow
import gleam/erlang/process
import gleam/option.{Some}
import pog

pub fn reminders(name: String) {
  let ctx = context.rooted(name, codec.text)
  let started = storage.table(ctx, "started", codec.text, codec.boolean)
  let counts = storage.table(ctx, "counts", codec.text, codec.integer)
  let remind =
    workflow.at(
      ctx,
      "remind",
      fn(id) { id },
      codec.text,
      codec.integer,
      codec.unit,
    )
  let start =
    workflow.at(ctx, "start", fn(id) { id }, codec.text, codec.unit, codec.text)
  let scheduling =
    workflow.define(
      start,
      storage.value(started, fn(id) { id }, False),
      decide: fn(active, _facts, id, _now) {
        case active {
          True -> folio.Refuse("already scheduled")
          False -> folio.Accept(Nil, id)
        }
      },
      evolve: fn(_, _) { True },
      react: fn(_, id, now) { [workflow.arm("review", now + 10, remind, id)] },
    )
  let reminding =
    workflow.define(
      remind,
      storage.value(counts, fn(id) { id }, 0),
      decide: fn(n, _facts, _id, _now) { folio.Accept(n + 1, 1) },
      evolve: fn(n, delta) { n + delta },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(definition) =
    ctx
    |> context.storage([storage.define(started), storage.define(counts)])
    |> context.workflow(scheduling)
    |> context.workflow(reminding)
    |> context.build
  #(definition, start, storage.read(counts))
}

pub fn memory() -> Nil {
  let #(definition, start, count) = reminders("doc_readme")
  let s = runtime.memory(definition)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "first", start, "one")
  let assert Ok(#(s, folio.Refused("already scheduled"))) =
    runtime.submit(s, "second", start, "one")
  // The same ID and command returns the recorded outcome.
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "first", start, "one")
  // A memory store's clock starts at 0 and only moves forward.
  let assert Ok(s) = runtime.at(s, 9)
  let assert Ok([]) = runtime.ready(s, 10)
  let assert Ok(s) = runtime.at(s, 10)
  let assert Ok([due]) = runtime.ready(s, 10)
  // A delivery returns what its turn recorded, as encoded text.
  let assert Ok(#(s, folio.Delivered("remind", folio.Accepted("1")))) =
    runtime.deliver(s, due)
  let assert Ok(Some(1)) = runtime.inspect(s, count("one"))
  Nil
}

pub fn postgres(pool: process.Name(pog.Message)) -> Nil {
  let #(definition, start, count) = reminders("doc_readme")
  // Deployment step, under the schema owner.
  let assert Ok(Nil) = runtime.migrate(definition, pool)
  // Application start: checks the live schema, runs no DDL.
  let assert Ok(store) = runtime.open(definition, pool)
  let assert Ok(runner) = runtime.start(store, 50)
  // The database stamps each turn with its own clock.
  let assert Ok(#(_, folio.Accepted(Nil))) =
    runtime.submit(store, "first", start, "one")
  let delivered =
    wait(fn() { runtime.inspect(store, count("one")) == Ok(Some(1)) }, 200)
  let assert Ok(Nil) = runtime.stop(runner)
  let assert True = delivered
  Nil
}

fn wait(done: fn() -> Bool, attempts: Int) -> Bool {
  case done(), attempts {
    True, _ -> True
    False, 0 -> False
    False, _ -> {
      process.sleep(10)
      wait(done, attempts - 1)
    }
  }
}

pub fn main() -> Nil {
  memory()
  postgres(check.connect())
}
