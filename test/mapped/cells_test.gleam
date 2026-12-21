import folio/codec
import folio/context
import folio/data
import folio/error
import folio/runtime
import folio/storage
import folio/workflow
import gleam/list
import gleam/option.{None, Some}
import mapped/order_lines

pub fn child_cells_memory_test() -> Nil {
  let assert Ok(app) = order_lines.new("shop")
  let s = order_lines.scenario(runtime.memory(app.definition, Nil), app)
  list.each(order_lines.audited, fn(id) {
    let assert Ok(runtime.Reproduced) = runtime.replay(s, id)
  })
  Nil
}

pub fn only_changed_rows_are_written_test() -> Nil {
  let assert Ok(app) = order_lines.new("shop")
  let s = runtime.memory(app.definition, Nil)
  let assert Ok(#(s, runtime.Accepted(2))) =
    runtime.submit(
      s,
      "create",
      app.edit,
      #("o", [
        #("a", Some(1)),
        #("b", Some(2)),
      ]),
    )
  let assert Ok(cells) =
    runtime.inspect(s, data.cells(data.within(app.lines, "o")))
  let assert [#("a", 1), #("b", 2)] = data.entries(cells)
  // Unchanged a, changed b, new c: two writes.
  let assert 2 =
    list.length(data.upsert(cells, [#("a", 1), #("b", 3), #("c", 1)]))
  let assert [] = data.upsert(cells, [#("a", 1), #("b", 2)])
  let assert Ok(empty) =
    runtime.inspect(s, data.cells(data.within(app.lines, "none")))
  let assert [] = data.entries(empty)
  Nil
}

/// Cells read in one attempt cannot authorize a write in another.
pub fn stale_child_cells_test() -> Nil {
  let ctx = context.new("stale")
  let #(ctx, table) =
    storage.groups(ctx, "lines", codec.text, codec.text, codec.integer)
  let #(ctx, ep) =
    workflow.apart(
      ctx,
      "set",
      identity: codec.text,
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let build = fn(load) {
    let assert Ok(definition) =
      ctx
      |> context.workflow(
        workflow.define(
          ep,
          storage.rows(
            load: load,
            project: fn(cells) { #(data.entries(cells), Nil) },
            save: fn(cells, _, _) { data.upsert(cells, [#("x", 1)]) },
          ),
          decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
          evolve: fn(rows, _) { rows },
          react: fn(_, _, _) { [] },
        ),
      )
      |> context.build
    runtime.memory(definition, Nil)
  }
  let original = build(fn(g) { data.cells(data.within(table, g)) })
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(original, "first", ep, "g")
  let assert Ok(cells) =
    runtime.inspect(original, data.cells(data.within(table, "g")))
  let later = build(fn(_) { data.yield(cells) })
  let assert Error(error.StaleWrite("lines")) =
    runtime.submit(later, "second", ep, "g")
  let assert Ok(None) = runtime.audit(later, "second")
  Nil
}
