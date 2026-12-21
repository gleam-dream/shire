import folio
import folio/codec
import folio/columns
import folio/data
import folio/error
import folio/mapping
import gleam/option

type Draft {
  Editing(List(String))
  Locked(List(String))
}

// No Codec(Draft) and no database tables. Even the timer runs through the
// normal delivery path. Branching from an older snapshot keeps it editable.
pub fn native_timer_test() -> Nil {
  let ctx = folio.rootless("editor")
  let edit =
    folio.apart(
      ctx,
      "edit",
      codec.unit,
      fn(_) { Nil },
      codec.text,
      codec.integer,
      codec.text,
    )
  let rule =
    folio.rule(
      fn(draft, _, text, _) {
        case draft, text {
          Locked(_), _ -> folio.Refuse("locked")
          Editing(lines), "" -> folio.Accept(0, Locked(lines))
          Editing(lines), _ -> folio.Accept(1, Editing([text, ..lines]))
        }
      },
      fn(_, next) { next },
      fn(next, _, now) {
        case next {
          Locked(_) -> []
          Editing(_) -> [folio.arm("lock", now + 5, edit, "")]
        }
      },
    )
  let assert Ok(start) =
    folio.native(ctx, Editing([]), [
      folio.projected(edit, rule, mapping.whole()),
    ])
  let assert Ok(start) = folio.set_time(start, 1)
  let assert Ok(#(s, folio.Accepted(1))) =
    folio.submit(start, "one", edit, "first")
  let assert Ok([]) = folio.ready(s, 10)
  let assert Ok(at_six) = folio.set_time(s, 6)
  let assert Ok([ticket]) = folio.ready(at_six, 10)
  let assert Ok(#(done, _)) = folio.deliver(at_six, ticket)
  let assert Ok(done) = folio.set_time(done, 7)
  let assert Ok(#(done, _)) = folio.deliver(done, ticket)
  let assert Ok(done) = folio.set_time(done, 100)
  let assert Ok([]) = folio.ready(done, 10)
  let assert Ok(#(done, folio.Refused("locked"))) =
    folio.submit(done, "two", edit, "second")
  let assert Ok(#(_, folio.Accepted(1))) =
    folio.submit(s, "two", edit, "second")
  let assert Ok(#(_, folio.Accepted(1))) =
    folio.submit(done, "one", edit, "first")
  let assert Ok(folio.Reproduced) = folio.replay_delivery(done, ticket)
  let assert Ok(folio.Reproduced) = folio.replay(done, "one")
  let assert Ok(folio.Reproduced) = folio.replay(done, "two")
  Nil
}

pub fn named_schema_test() -> Nil {
  let ctx = folio.rootless("schema_test")
  let space = folio.space(ctx)
  let bad = data.records(space, "items", "id", columns.boolean("id"))
  let assert Error(folio.Duplicate("id")) =
    folio.build(ctx, [data.define(bad)], [])
  let bad = data.records(space, "items", "id", columns.text("bad name"))
  let assert Error(folio.InvalidName("bad name")) =
    folio.build(ctx, [data.define(bad)], [])
  let wrong = data.table(space, "parent", codec.text, codec.integer)
  let child =
    data.children(space, "items", "parent", wrong, "id", columns.text("title"))
  let assert Error(folio.InvalidParent("items")) =
    folio.build(ctx, [data.define(wrong), data.grouped(child)], [])
  // A child cannot hang off another child group: name the table.
  let parent = data.records(space, "accounts", "id", columns.text("name"))
  let invoices =
    data.children(
      space,
      "invoices",
      "account",
      parent,
      "id",
      columns.integer("n"),
    )
  let payments =
    data.children(
      space,
      "payments",
      "invoice",
      data.within(invoices, "acme"),
      "id",
      columns.integer("amount"),
    )
  let assert Error(folio.InvalidParent("payments")) =
    folio.build(
      ctx,
      [data.define(parent), data.grouped(invoices), data.grouped(payments)],
      [],
    )
  Nil
}

pub fn invalid_column_values_test() -> Nil {
  let ctx = folio.rooted("numbers", codec.unit)
  let values =
    data.records(folio.space(ctx), "amounts", "id", columns.integer("n"))
  let ep =
    folio.at(ctx, "set", fn(_) { Nil }, codec.integer, codec.unit, codec.unit)
  let m =
    folio.single(
      ep,
      fn(_) { data.get(values, "x") },
      0,
      folio.rule(
        fn(_, _, n, _) { folio.Accept(Nil, n) },
        fn(_, n) { n },
        fn(_, _, _) { [] },
      ),
    )
  let assert Ok(p) = folio.build(ctx, [data.define(values)], [m])
  let s = folio.memory(p)
  let assert Error(error.Invalid("amounts")) =
    folio.submit(s, "id", ep, 9_223_372_036_854_775_808)
  let assert Ok(option.None) = folio.audit(s, "id")
  let assert Ok(#(s, _)) = folio.submit(s, "id", ep, -9_223_372_036_854_775_808)
  let assert Ok([#("x", -9_223_372_036_854_775_808)]) =
    folio.inspect(s, data.all(values))
  Nil
}

type Status {
  Open
  Paid
  Void
}

pub fn enum_codec_test() -> Nil {
  let status = codec.enum([#("open", Open), #("paid", Paid)])
  let assert Ok("paid") = codec.verified(status, Paid)
  let assert Ok(Open) = status.decode("open")
  let assert Error(Nil) = status.decode("void")
  // A variant left out of the list cannot be written.
  let assert Error(Nil) = codec.verified(status, Void)
  // Tags are part of the durable format.
  let renamed = codec.enum([#("open", Open), #("settled", Paid)])
  let assert True = status.format != renamed.format
  Nil
}

pub fn enum_column_test() -> Nil {
  let ctx = folio.rooted("enums", codec.text)
  let space = folio.space(ctx)
  let fields = columns.enum("status", [#("open", Open), #("paid", Paid)])
  let invoices = data.records(space, "invoices", "id", fields)
  let ep =
    folio.at(
      ctx,
      "set",
      fn(id: #(String, Status)) { id.0 },
      codec.pair(
        codec.text,
        codec.enum([#("open", Open), #("paid", Paid), #("void", Void)]),
      ),
      codec.unit,
      codec.unit,
    )
  let m =
    folio.machine(
      ep,
      fn(cmd: #(String, Status)) { data.get(invoices, cmd.0) },
      fn(cell) { #(cell, Nil) },
      folio.rule(
        fn(_, _, cmd: #(String, Status), _) { folio.Accept(Nil, cmd.1) },
        fn(cell, _) { cell },
        fn(_, _, _) { [] },
      ),
      fn(cell, _, status) { [data.put(cell, status)] },
    )
  let assert Ok(program) = folio.build(ctx, [data.define(invoices)], [m])
  let store = folio.memory(program)
  let assert Ok(#(store, folio.Accepted(Nil))) =
    folio.submit(store, "a", ep, #("x", Paid))
  let assert Ok([#("x", Paid)]) = folio.inspect(store, data.all(invoices))
  // The column does not list Void, so the turn fails before it commits.
  let assert Error(_) = folio.submit(store, "b", ep, #("x", Void))
  let assert Ok([#("x", Paid)]) = folio.inspect(store, data.all(invoices))
  Nil
}
