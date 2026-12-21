//// Declared tables and the authority to write their rows, in memory.

import folio/codec
import folio/context
import folio/data
import folio/error
import folio/runtime
import folio/storage
import folio/workflow
import gleam/option

fn quiet(_, _, _) {
  []
}

pub fn duplicate_declaration_test() -> Nil {
  let ctx = context.new("warehouse")
  let #(ctx, _) = storage.table(ctx, "stock", codec.text, codec.integer)
  let #(ctx, _) = storage.table(ctx, "stock", codec.text, codec.text)
  let assert Error(context.Duplicate("stock")) = context.build(ctx)
  Nil
}

/// A context whose workflow reads a table declared on a builder that was
/// then dropped: `let #(_, t) = storage.table(…)` compiles, and `build`
/// cannot see a table it was never given. Returns the definition, the
/// workflow's address and the dropped table.
pub fn dropped_table(name: String) {
  let ctx = context.new(name)
  let #(ctx, kept) = storage.table(ctx, "kept", codec.text, codec.integer)
  let #(_, dropped) = storage.table(ctx, "dropped", codec.text, codec.integer)
  let #(ctx, count) =
    workflow.apart(
      ctx,
      "count",
      identity: codec.text,
      key: fn(k) { k },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(workflow.define(
      count,
      storage.rows(
        load: fn(k) {
          use cell <- data.read(data.get(kept, k))
          use _ <- data.read(data.get(dropped, k))
          data.yield(cell)
        },
        project: fn(cell) { #(option.unwrap(data.value(cell), 0), cell) },
        save: fn(cell, n, _) { [data.put(cell, n)] },
      ),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, n + 1) },
      evolve: fn(_, n) { n },
      react: quiet,
    ))
    |> context.build
  #(definition, count, kept, dropped)
}

/// Dropping the builder a declaration returns is refused at run time: a
/// turn that reads the dropped table, and a read of it, fail with
/// `Mismatch` and record nothing.
pub fn dropped_declaration_test() -> Nil {
  let #(definition, count, kept, dropped) = dropped_table("dropping")
  let store = runtime.memory(definition, Nil)
  let assert Error(error.Mismatch("dropped")) =
    runtime.submit(store, "one", count, "x")
  let assert Ok(option.None) = runtime.audit(store, "one")
  let assert Error(error.Mismatch("dropped")) =
    runtime.inspect(store, data.get(dropped, "x"))
  let assert Ok(option.None) = runtime.inspect(store, data.reader(kept)("x"))
  Nil
}

pub fn snapshot_cannot_authorize_test() -> Nil {
  let ctx = context.new("accounts")
  let #(ctx, table) = storage.table(ctx, "total", codec.text, codec.integer)
  let #(ctx, ep) =
    workflow.apart(
      ctx,
      "increment",
      identity: codec.text,
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let build = fn(load) {
    let assert Ok(definition) =
      ctx
      |> context.workflow(workflow.define(
        ep,
        storage.rows(
          load: load,
          project: fn(cell) { #(option.unwrap(data.value(cell), 0), Nil) },
          save: fn(cell, value, _) { [data.put(cell, value)] },
        ),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, 1) },
        evolve: fn(n, d) { n + d },
        react: quiet,
      ))
      |> context.build
    runtime.memory(definition, Nil)
  }
  let original = build(fn(k) { data.get(table, k) })
  let assert Ok(cell) = runtime.inspect(original, data.get(table, "a"))
  let later = build(fn(_) { data.yield(cell) })
  let assert Error(error.StaleWrite("total")) =
    runtime.submit(later, "a", ep, "a")
  Nil
}

pub fn a_row_written_twice_test() -> Nil {
  let ctx = context.new("safe")
  let #(ctx, t) = storage.table(ctx, "value", codec.text, codec.integer)
  let #(ctx, ep) =
    workflow.apart(
      ctx,
      "update",
      identity: codec.text,
      key: fn(key) { key },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(workflow.define(
      ep,
      storage.rows(
        load: fn(k) { data.get(t, k) },
        project: fn(_) { #(Nil, Nil) },
        save: fn(cell, _, _) { [data.put(cell, 1), data.remove(cell)] },
      ),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: quiet,
    ))
    |> context.build
  let start = runtime.memory(definition, Nil)
  let assert Error(error.DuplicateWrite("value")) =
    runtime.submit(start, "msg", ep, "x")
  let assert Ok(option.None) = runtime.audit(start, "msg")
  let #(_, elsewhere) =
    storage.table(context.new("safe"), "value", codec.text, codec.integer)
  let assert Error(error.Mismatch("value")) =
    runtime.inspect(start, data.get(elsewhere, "x"))
  Nil
}
