import folio/codec
import folio/columns
import folio/context
import folio/data
import folio/error
import folio/mapping
import folio/runtime
import folio/storage
import folio/workflow
import gleam/option.{Some}

type Draft {
  Editing(List(String))
  Locked(List(String))
}

fn draft_codec() -> codec.Codec(Draft) {
  let editing = codec.variant("editing", codec.list(codec.text), Editing)
  let locked = codec.variant("locked", codec.list(codec.text), Locked)
  codec.variants([codec.case_of(editing), codec.case_of(locked)], fn(draft) {
    case draft {
      Editing(lines) -> codec.tag(editing, lines)
      Locked(lines) -> codec.tag(locked, lines)
    }
  })
}

// One draft as a single document. The timer runs through the normal
// delivery path, and branching from an older snapshot keeps it editable.
pub fn document_timer_test() -> Nil {
  let ctx = context.new("editor")
  let #(ctx, drafts) = storage.table(ctx, "drafts", codec.unit, draft_codec())
  let #(ctx, edit) =
    workflow.apart(
      ctx,
      "edit",
      codec.unit,
      fn(_) { Nil },
      codec.text,
      codec.integer,
      codec.text,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        edit,
        mapping.document(
          drafts,
          key: fn(_) { Nil },
          initial: Editing([]),
          project: fn(draft, _) { #(draft, Nil) },
          save: fn(_, _, next, _) { next },
        ),
        decide: fn(draft, _, text, _) {
          case draft, text {
            Locked(_), _ -> workflow.Refuse("locked")
            Editing(lines), "" -> workflow.Accept(0, Locked(lines))
            Editing(lines), _ -> workflow.Accept(1, Editing([text, ..lines]))
          }
        },
        evolve: fn(_, next) { next },
        react: fn(next, _, now) {
          case next {
            Locked(_) -> []
            Editing(_) -> [workflow.arm("lock", now + 5, edit, "")]
          }
        },
      ),
    )
    |> context.build
  let assert Ok(start) = runtime.at(runtime.memory(definition), 1)
  let assert Ok(#(s, runtime.Accepted(1))) =
    runtime.submit(start, "one", edit, "first")
  let assert Ok([]) = runtime.ready(s, 10)
  let assert Ok(at_six) = runtime.at(s, 6)
  let assert Ok([ticket]) = runtime.ready(at_six, 10)
  let assert Ok(#(done, _)) = runtime.deliver(at_six, ticket)
  let assert Ok(done) = runtime.at(done, 7)
  let assert Ok(#(done, _)) = runtime.deliver(done, ticket)
  let assert Ok(done) = runtime.at(done, 100)
  let assert Ok([]) = runtime.ready(done, 10)
  let assert Ok(#(done, runtime.Refused("locked"))) =
    runtime.submit(done, "two", edit, "second")
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(s, "two", edit, "second")
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(done, "one", edit, "first")
  let assert Ok(Some(Locked(["first"]))) =
    runtime.inspect(done, data.reader(drafts)(Nil))
  let assert Ok(runtime.Reproduced) = runtime.replay_delivery(done, ticket)
  let assert Ok(runtime.Reproduced) = runtime.replay(done, "one")
  let assert Ok(runtime.Reproduced) = runtime.replay(done, "two")
  Nil
}

pub fn named_schema_test() -> Nil {
  let schema = context.new("schema_test")
  let #(ctx, _) = storage.records(schema, "items", "id", columns.boolean("id"))
  let assert Error(context.Duplicate("id")) = context.build(ctx)
  let #(ctx, _) =
    storage.records(schema, "items", "id", columns.text("bad name"))
  let assert Error(context.InvalidName("bad name")) = context.build(ctx)
  let #(ctx, wrong) = storage.table(schema, "parent", codec.text, codec.integer)
  let #(ctx, _) =
    storage.children(ctx, "items", "parent", wrong, "id", columns.text("title"))
  let assert Error(context.InvalidParent("items")) = context.build(ctx)
  // A child cannot hang off another child group: name the table.
  let #(ctx, parent) =
    storage.records(schema, "accounts", "id", columns.text("name"))
  let #(ctx, invoices) =
    storage.children(
      ctx,
      "invoices",
      "account",
      parent,
      "id",
      columns.integer("n"),
    )
  let #(ctx, _) =
    storage.children(
      ctx,
      "payments",
      "invoice",
      data.within(invoices, "acme"),
      "id",
      columns.integer("amount"),
    )
  let assert Error(context.InvalidParent("payments")) = context.build(ctx)
  // A parent declared on another builder is not this context's table.
  let #(_, stranger) =
    storage.records(schema, "accounts", "id", columns.text("name"))
  let #(ctx, _) =
    storage.children(
      schema,
      "invoices",
      "account",
      stranger,
      "id",
      columns.integer("n"),
    )
  let assert Error(context.InvalidParent("invoices")) = context.build(ctx)
  Nil
}

pub fn every_address_needs_a_workflow_test() -> Nil {
  let ctx = context.new("registry")
  let #(ctx, first) =
    workflow.apart(
      ctx,
      "first",
      codec.text,
      fn(k) { k },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let #(ctx, second) =
    workflow.apart(
      ctx,
      "second",
      codec.text,
      fn(k) { k },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let define = fn(address) {
    workflow.define(
      address,
      mapping.rows(
        load: fn(_) { data.yield(Nil) },
        project: fn(_) { #(Nil, Nil) },
        save: fn(_, _, _) { [] },
      ),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(_, _, _) { [] },
    )
  }
  // An address sent to but never defined would fail every turn.
  let assert Error(context.Undefined("second")) =
    ctx |> context.workflow(define(first)) |> context.build
  let assert Error(context.Undefined("first")) = context.build(ctx)
  let assert Ok(_) =
    ctx
    |> context.workflow(define(first))
    |> context.workflow(define(second))
    |> context.build
  // An address declared on a dropped builder is not this context's.
  let #(_, dropped) =
    workflow.apart(
      ctx,
      "third",
      codec.text,
      fn(k) { k },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let assert Error(context.ForeignDeclaration("third")) =
    ctx
    |> context.workflow(define(first))
    |> context.workflow(define(second))
    |> context.workflow(define(dropped))
    |> context.build
  // Two declarations of one name are a duplicate, defined or not.
  let #(twice, _) =
    workflow.apart(
      ctx,
      "first",
      codec.text,
      fn(k) { k },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let assert Error(context.Duplicate("first")) =
    twice
    |> context.workflow(define(first))
    |> context.workflow(define(second))
    |> context.build
  Nil
}

pub fn invalid_column_values_test() -> Nil {
  let ctx = context.rooted("numbers", codec.unit)
  let #(ctx, values) =
    storage.records(ctx, "amounts", "id", columns.integer("n"))
  let #(ctx, ep) =
    workflow.at(
      ctx,
      "set",
      fn(_) { Nil },
      codec.integer,
      codec.unit,
      codec.unit,
    )
  let assert Ok(p) =
    ctx
    |> context.workflow(
      workflow.define(
        ep,
        storage.value(values, fn(_) { "x" }, 0),
        decide: fn(_, _, n, _) { workflow.Accept(Nil, n) },
        evolve: fn(_, n) { n },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.build
  let s = runtime.memory(p)
  let assert Error(error.Invalid("amounts")) =
    runtime.submit(s, "id", ep, 9_223_372_036_854_775_808)
  let assert Ok(option.None) = runtime.audit(s, "id")
  let assert Ok(#(s, _)) =
    runtime.submit(s, "id", ep, -9_223_372_036_854_775_808)
  let assert Ok([#("x", -9_223_372_036_854_775_808)]) =
    runtime.inspect(s, data.all(values))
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
  let ctx = context.rooted("enums", codec.text)
  let fields = columns.enum("status", [#("open", Open), #("paid", Paid)])
  let #(ctx, invoices) = storage.records(ctx, "invoices", "id", fields)
  let #(ctx, ep) =
    workflow.at(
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
  let assert Ok(program) =
    ctx
    |> context.workflow(
      workflow.define(
        ep,
        mapping.rows(
          load: fn(cmd: #(String, Status)) { data.get(invoices, cmd.0) },
          project: fn(cell) { #(cell, Nil) },
          save: fn(cell, _, status) { [data.put(cell, status)] },
        ),
        decide: fn(_, _, cmd: #(String, Status), _) {
          workflow.Accept(Nil, cmd.1)
        },
        evolve: fn(cell, _) { cell },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.build
  let store = runtime.memory(program)
  let assert Ok(#(store, runtime.Accepted(Nil))) =
    runtime.submit(store, "a", ep, #("x", Paid))
  let assert Ok([#("x", Paid)]) = runtime.inspect(store, data.all(invoices))
  // The column does not list Void, so the turn fails before it commits.
  let assert Error(_) = runtime.submit(store, "b", ep, #("x", Void))
  let assert Ok([#("x", Paid)]) = runtime.inspect(store, data.all(invoices))
  Nil
}
