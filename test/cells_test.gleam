import folio
import folio/codec
import folio/data
import folio/error
import folio/runtime
import gleam/list
import gleam/option.{None, Some}
import order_lines

pub fn child_cells_memory_test() -> Nil {
  let assert Ok(app) = order_lines.new("shop")
  let s = order_lines.scenario(runtime.memory(app.definition), app)
  list.each(order_lines.audited, fn(id) {
    let assert Ok(folio.Reproduced) = folio.replay(s, id)
  })
  Nil
}

pub fn only_changed_rows_are_written_test() -> Nil {
  let assert Ok(app) = order_lines.new("shop")
  let s = runtime.memory(app.definition)
  let assert Ok(#(s, folio.Accepted(2))) =
    runtime.submit(
      s,
      "create",
      0,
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
  let ctx = folio.rootless("stale")
  let table =
    data.groups(
      folio.space(ctx),
      "lines",
      codec.text,
      codec.text,
      codec.integer,
    )
  let ep =
    folio.apart(
      ctx,
      "set",
      codec.text,
      fn(k) { k },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let build = fn(load) {
    let m =
      folio.machine(
        ep,
        load,
        fn(cells) { #(data.entries(cells), Nil) },
        folio.rule(
          fn(_, _, _, _) { folio.Accept(Nil, Nil) },
          fn(rows, _) { rows },
          fn(_, _, _) { [] },
        ),
        fn(cells, _, _) { data.upsert(cells, [#("x", 1)]) },
      )
    let assert Ok(program) = folio.build(ctx, [data.grouped(table)], [m])
    folio.memory(program)
  }
  let original = build(fn(g) { data.cells(data.within(table, g)) })
  let assert Ok(#(_, folio.Accepted(Nil))) =
    folio.submit(original, "first", 1, ep, "g")
  let assert Ok(cells) =
    folio.inspect(original, data.cells(data.within(table, "g")))
  let later = build(fn(_) { data.yield(cells) })
  let assert Error(error.StaleWrite("lines")) =
    folio.submit(later, "second", 2, ep, "g")
  let assert Ok(None) = folio.audit(later, "second")
  Nil
}
