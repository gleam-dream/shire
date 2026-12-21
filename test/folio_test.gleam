import folio/codec
import folio/context
import folio/data
import folio/error
import folio/runtime
import folio/storage
import folio/workflow
import gleam/erlang/process
import gleam/option.{Some}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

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

pub fn transactional_memory_test() -> Nil {
  let ctx = context.rooted("stockroom", codec.text)
  let #(ctx, table) = storage.table(ctx, "stock", codec.text, codec.integer)
  let #(ctx, add) =
    workflow.at(
      ctx,
      "add",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(workflow.define(
      add,
      storage.rows(
        load: fn(key) {
          use row <- data.read(data.get(table, key))
          data.yield(#(option.unwrap(data.value(row), 0), row))
        },
        project: fn(pair) { #(pair.0, pair.1) },
        save: fn(pair, n, _) { [data.put(pair.1, n)] },
      ),
      decide: fn(s, _, _, _) { workflow.Accept(s + 1, 1) },
      evolve: fn(s, d) { s + d },
      react: quiet,
    ))
    |> context.build
  let initial = runtime.memory(definition, Nil)
  let assert Ok(#(store, runtime.Accepted(1))) =
    runtime.submit(initial, "a", add, "shoe")
  let assert Ok(#(store, runtime.Accepted(1))) =
    runtime.submit(store, "a", add, "shoe")
  let assert Error(error.ReusedId) = runtime.submit(store, "a", add, "sock")
  let assert Ok(#(store, runtime.Accepted(2))) =
    runtime.submit(store, "b", add, "shoe")
  let assert Ok([#("shoe", 2)]) = runtime.inspect(store, data.all(table))
  let assert Ok([]) = runtime.inspect(initial, data.all(table))
  Nil
}

pub fn journal_test() -> Nil {
  let ctx = context.new("audit")
  let #(ctx, ep) =
    workflow.apart(
      ctx,
      "timer",
      identity: codec.integer,
      key: fn(i) { i },
      command: codec.integer,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        ep,
        storage.rows(
          load: fn(_) { data.yield(Nil) },
          project: fn(_) { #(0, Nil) },
          save: fn(_, _, _) { [] },
        ),
        decide: fn(_, _, i, now) { workflow.Accept(i + now, i) },
        evolve: fn(_, i) { i },
        react: fn(n, _, t) {
          [workflow.arm(ep, n + 1, slot: "due", due: t + 1)]
        },
      ),
    )
    |> context.build
  let assert Ok(s) = runtime.at(runtime.memory(definition, Nil), 3)
  let assert Ok(#(s, runtime.Accepted(8))) = runtime.submit(s, "job", ep, 5)
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "job")
  let assert Ok([]) = runtime.ready(s, 1)
  let assert Ok(s) = runtime.at(s, 4)
  let assert Ok([ticket]) = runtime.ready(s, 1)
  let assert Ok(#(s, runtime.Recorded("timer", runtime.Accepted("10")))) =
    runtime.deliver(s, ticket)
  // A redelivery returns the receipt; deciding again would answer 11.
  let assert Ok(s) = runtime.at(s, 5)
  let assert Ok(#(s, runtime.Recorded("timer", runtime.Accepted("10")))) =
    runtime.deliver(s, ticket)
  let assert Ok([_]) = runtime.ready(s, 5)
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

pub fn cross_context_and_slot_test() -> Nil {
  let ctx = context.new("labels")
  let other = context.new("labels")
  let #(other, target) =
    workflow.apart(
      other,
      "post",
      identity: codec.text,
      key: fn(s) { s },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, local) =
    workflow.apart(
      ctx,
      "post",
      identity: codec.text,
      key: fn(s) { s },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let member =
    workflow.define(
      local,
      storage.rows(
        load: fn(_) { data.yield(Nil) },
        project: fn(_) { #(Nil, Nil) },
        save: fn(_, _, _) { [] },
      ),
      decide: fn(_, _, s, _) { workflow.Accept(Nil, s) },
      evolve: fn(_, _) { Nil },
      react: fn(_, s, _) {
        case s {
          "foreign" -> [workflow.send(target, "message")]
          "conflict" -> [
            workflow.disarm("alarm"),
            workflow.arm(local, "later", slot: "alarm", due: 5),
          ]
          _ -> [workflow.send(local, "another")]
        }
      },
    )
  let assert Error(context.ForeignDeclaration("post")) =
    other |> context.workflow(member) |> context.build
  let assert Ok(p) = ctx |> context.workflow(member) |> context.build
  let store = runtime.memory(p, Nil)
  let assert Error(error.Mismatch("post")) =
    runtime.submit(store, "id", target, "x")
  let assert Error(error.Mismatch("post")) =
    runtime.submit(store, "id", local, "foreign")
  let assert Error(error.DuplicateSlot("alarm")) =
    runtime.submit(store, "id", local, "conflict")
  let assert Ok(#(s, _)) = runtime.submit(store, "id", local, "ok")
  let assert Ok([w]) = runtime.ready(s, 1)
  let assert Error(error.Mismatch("labels")) =
    runtime.deliver(runtime.memory(p, Nil), w)
  let assert Ok(#(s, runtime.Recorded("post", runtime.Accepted("")))) =
    runtime.deliver(s, w)
  let assert Ok(runtime.Reproduced) = runtime.replay_delivery(s, w)
  let assert Ok([_]) = runtime.ready(s, 5)
  Nil
}

pub fn absent_pool_test() -> Nil {
  let ctx = context.new("unstarted")
  let #(ctx, inbox) =
    workflow.apart(
      ctx,
      "inbox",
      identity: codec.text,
      key: fn(s) { s },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(workflow.define(
      inbox,
      storage.rows(
        load: fn(_) { data.yield(Nil) },
        project: fn(_) { #(Nil, Nil) },
        save: fn(_, _, _) { [] },
      ),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: quiet,
    ))
    |> context.build
  let assert Error(error.Busy) =
    runtime.migrate(definition, process.new_name("absent_pool"))
  let assert Error(error.Busy) =
    runtime.open(definition, process.new_name("absent_pool"))
  Nil
}

pub fn ambiguity_and_codec_test() -> Nil {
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
  let assert Error(error.Invalid(_)) =
    runtime.submit(start, "msg", ep, "a\u{0000}b")
  let assert Ok(option.None) = runtime.audit(start, "msg")
  let assert Error(context.InvalidName(_)) =
    context.build(context.new("x;drop"))
  let #(_, elsewhere) =
    storage.table(context.new("safe"), "value", codec.text, codec.integer)
  let assert Error(error.Mismatch("value")) =
    runtime.inspect(start, data.get(elsewhere, "x"))
  let lossy =
    codec.custom(format: "lossy", encode: fn(_: Int) { "1" }, decode: fn(_) {
      Ok(1)
    })
  let #(ctx, bad) =
    workflow.apart(
      context.new("safe"),
      "bad",
      identity: codec.integer,
      key: fn(n) { n },
      command: lossy,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(workflow.define(
      bad,
      storage.rows(
        load: fn(_) { data.yield(Nil) },
        project: fn(_) { #(Nil, Nil) },
        save: fn(_, _, _) { [] },
      ),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: quiet,
    ))
    |> context.build
  let assert Error(error.Invalid("lossy")) =
    runtime.submit(runtime.memory(definition, Nil), "bad", bad, 2)
  Nil
}

fn stamped() -> #(context.Definition(mode), workflow.Address(Int, Int, Nil)) {
  let ctx = context.new("stamps")
  let #(ctx, ep) =
    workflow.apart(
      ctx,
      "stamp",
      identity: codec.text,
      key: fn(_) { "one" },
      command: codec.integer,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        ep,
        storage.rows(
          load: fn(_) { data.yield(Nil) },
          project: fn(_) { #(Nil, Nil) },
          save: fn(_, _, _) { [] },
        ),
        decide: fn(_, _, delay, now) { workflow.Accept(now, delay) },
        evolve: fn(_, _) { Nil },
        react: fn(_, delay, now) {
          case delay > 0 {
            True -> [workflow.arm(ep, 0, slot: "later", due: now + delay)]
            False -> []
          }
        },
      ),
    )
    |> context.build
  #(definition, ep)
}

pub fn memory_clock_moves_only_forward_test() -> Nil {
  let #(definition, _) = stamped()
  let store = runtime.memory(definition, Nil)
  let assert Ok(0) = runtime.now(store)
  let assert Ok(store) = runtime.at(store, 50)
  let assert Ok(store) = runtime.at(store, 50)
  let assert Ok(50) = runtime.now(store)
  let assert Error(error.Invalid("time")) = runtime.at(store, 49)
  let assert Error(error.Invalid("time")) = runtime.at(store, -1)
  let assert Error(error.Invalid("time")) =
    runtime.at(runtime.memory(definition, Nil), -1)
  let assert Ok(_) =
    runtime.at(runtime.memory(definition, Nil), 9_223_372_036_854_775_807)
  let assert Error(error.Invalid("time")) =
    runtime.at(runtime.memory(definition, Nil), 9_223_372_036_854_775_808)
  // A refused time leaves the clock where it was.
  let assert Ok(50) = runtime.now(store)
  Nil
}

pub fn turns_see_the_set_clock_test() -> Nil {
  let #(definition, ep) = stamped()
  let assert Ok(store) = runtime.at(runtime.memory(definition, Nil), 1000)
  let assert Ok(#(store, runtime.Accepted(1000))) =
    runtime.submit(store, "first", ep, 5)
  let assert Ok(Some(entry)) = runtime.audit(store, "first")
  let assert 1000 = entry.time
  let assert Ok([]) = runtime.ready(store, 10)
  let assert Ok(store) = runtime.at(store, 1004)
  let assert Ok([]) = runtime.ready(store, 10)
  let assert Ok(store) = runtime.at(store, 1005)
  let assert Ok([ticket]) = runtime.ready(store, 10)
  let assert 1005 = runtime.due(ticket)
  let assert Ok(store) = runtime.at(store, 1007)
  let assert Ok(#(store, runtime.Recorded("stamp", runtime.Accepted("1007")))) =
    runtime.deliver(store, ticket)
  let assert Ok(Some(audit)) = runtime.audit_delivery(store, runtime.id(ticket))
  let assert 1007 = audit.time
  Nil
}

pub fn early_delivery_is_too_early_test() -> Nil {
  let #(definition, ep) = stamped()
  let assert Ok(#(store, _)) =
    runtime.submit(runtime.memory(definition, Nil), "first", ep, 5)
  let assert Ok(later) = runtime.at(store, 5)
  let assert Ok([ticket]) = runtime.ready(later, 10)
  // The same ticket, delivered from the store whose clock is still 0.
  let assert Error(error.TooEarly) = runtime.deliver(store, ticket)
  let assert Ok(at_four) = runtime.at(store, 4)
  let assert Error(error.TooEarly) = runtime.deliver(at_four, ticket)
  let assert Ok(#(_, runtime.Recorded(_, runtime.Accepted("5")))) =
    runtime.deliver(later, ticket)
  Nil
}
