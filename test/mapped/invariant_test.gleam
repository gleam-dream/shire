import folio/codec
import folio/columns
import folio/context
import folio/data
import folio/error
import folio/port
import folio/runtime
import folio/storage
import folio/workflow
import gleam/option.{None, Some}
import gleam/string
import mapped/crew

fn opened(
  app: crew.Crew(port.Memory(Nil)),
  cap: Int,
) -> runtime.Store(port.Memory(Nil)) {
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(runtime.memory(app.definition, Nil), "open-a", app.open, #(
      "a",
      cap,
    ))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "open-b", app.open, #("b", cap))
  s
}

fn trace(s: runtime.Store(m), id: String) -> String {
  let assert Ok(Some(audit)) = runtime.audit(s, id)
  audit.trace
}

pub fn pass_is_recorded_and_replayed_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let s = opened(app, 2)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "ann", app.join, #("a", "ann"))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "bob", app.join, #("a", "bob"))
  let assert Ok(2) = runtime.inspect(s, app.staff("a"))
  // The post-write observations are part of the trace: two staff seen.
  let assert True =
    string.contains(trace(s, "bob"), "\"invariants\":")
    && string.contains(trace(s, "bob"), "\"count\":true")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "bob")
  Nil
}

pub fn breach_is_durable_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let s = opened(app, 1)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "ann", app.join, #("a", "ann"))
  let assert Ok([_]) = runtime.ready(s, 10)
  let assert Ok(#(s, runtime.InvariantViolation("within_capacity"))) =
    runtime.submit(s, "bob", app.join, #("a", "bob"))
  // Domain edits and effects were discarded: one row, one queued note.
  let assert Ok(1) = runtime.inspect(s, app.staff("a"))
  let assert Ok([_]) = runtime.ready(s, 10)
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "bob")
  // The breach is recorded with its observations.
  let assert True = string.contains(trace(s, "bob"), "\"invariants\":")
  // A duplicate returns the same outcome, even once it would now pass.
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "raise", app.open, #("a", 5))
  let assert Ok(#(s, runtime.InvariantViolation("within_capacity"))) =
    runtime.submit(s, "bob", app.join, #("a", "bob"))
  let assert Error(error.ReusedId) =
    runtime.submit(s, "bob", app.join, #("a", "cid"))
  // A fresh ID is decided again against the new capacity.
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "bob-again", app.join, #("a", "bob"))
  let assert Ok(2) = runtime.inspect(s, app.staff("a"))
  Nil
}

pub fn lowering_the_capacity_is_checked_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let s = opened(app, 2)
  let assert Ok(#(s, _)) = runtime.submit(s, "ann", app.join, #("a", "ann"))
  let assert Ok(#(s, _)) = runtime.submit(s, "bob", app.join, #("a", "bob"))
  // The workflow writes only the shift row: guarded by key.
  let assert Ok(#(s, runtime.InvariantViolation("within_capacity"))) =
    runtime.submit(s, "shrink", app.open, #("a", 1))
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(s, "keep", app.open, #("a", 2))
  Nil
}

pub fn cross_root_apart_write_is_checked_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let s = opened(app, 1)
  let assert Ok(#(s, _)) = runtime.submit(s, "ann", app.join, #("a", "ann"))
  let assert Ok(#(s, _)) = runtime.submit(s, "bob", app.join, #("b", "bob"))
  // Leaving a is fine, arriving on a full b is not: neither row moves.
  let assert Ok(#(s, runtime.InvariantViolation("within_capacity"))) =
    runtime.submit(s, "move", app.move, #("ann", #("a", "b")))
  let assert Ok(1) = runtime.inspect(s, app.staff("a"))
  let assert Ok(1) = runtime.inspect(s, app.staff("b"))
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "move")
  let assert Ok(#(s, _)) = runtime.submit(s, "go", app.leave, #("b", "bob"))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "move-2", app.move, #("ann", #("a", "b")))
  // Both roots were checked on the post-write image, in root order.
  let assert Ok(#(_, checks)) =
    string.split_once(trace(s, "move-2"), "\"invariants\":")
  let assert Ok(#(first, second)) =
    string.split_once(checks, "\"table\":\"staff\",\"group\":\"b\"")
  let assert True =
    string.contains(first, "\"table\":\"staff\",\"group\":\"a\"")
    && string.contains(second, "\"rows\":[[\"\",\"1\"]]")
  let assert Ok(0) = runtime.inspect(s, app.staff("a"))
  Nil
}

pub fn breached_delivery_is_consumed_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let s = opened(app, 0)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "invite", app.invite, #("a", "ann"))
  let assert Ok([ticket]) = runtime.ready(s, 10)
  let assert Ok(#(s, runtime.Recorded("join", breach))) =
    runtime.deliver(s, ticket)
  let assert runtime.InvariantViolation("within_capacity") = breach
  let assert Ok([]) = runtime.ready(s, 10)
  let assert Ok(0) = runtime.inspect(s, app.staff("a"))
  let assert Ok(runtime.Reproduced) = runtime.replay_delivery(s, ticket)
  // Redelivery reuses the receipt.
  let assert Ok(#(_, runtime.Recorded("join", again))) =
    runtime.deliver(s, ticket)
  let assert True = again == breach
  Nil
}

pub fn untouched_turn_runs_no_check_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let s = opened(app, 0)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "note", app.note, #("hello", "world"))
  let assert False = string.contains(trace(s, "note"), "invariants")
  // A refusal writes nothing, so it is not checked either.
  let assert Ok(#(s, runtime.Refused("not on shift"))) =
    runtime.submit(s, "leave", app.leave, #("a", "nobody"))
  let assert False = string.contains(trace(s, "leave"), "invariants")
  // A rule that panics if it is ever asked: only guarded writes ask it.
  let ctx = context.rooted("lazy", codec.text)
  let #(ctx, rows) =
    storage.records(ctx, "rows", key_column: "id", fields: columns.text("v"))
  let #(ctx, other) = storage.table(ctx, "other", codec.text, codec.text)
  let #(ctx, put) =
    workflow.at(
      ctx,
      "put",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        put,
        storage.rows(
          load: fn(k) { data.get(other, k) },
          project: fn(_) { #(Nil, Nil) },
          save: fn(cell, _, _) { [data.put(cell, "x")] },
        ),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.invariant(
      name: "never",
      over: fn(_) { panic as "an untouched turn evaluated an invariant" },
      holds: fn(_: Nil) { True },
      guards: [storage.by_key(rows)],
    )
    |> context.build
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(runtime.memory(definition, Nil), "x", put, "k")
  Nil
}

pub fn negative_control_test() -> Nil {
  // The same forgetful workflows without the invariant overfill a shift.
  let assert Ok(app) = crew.new("crew", False)
  let s = opened(app, 1)
  let assert Ok(#(s, _)) = runtime.submit(s, "ann", app.join, #("a", "ann"))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "bob", app.join, #("a", "bob"))
  let assert Ok(2) = runtime.inspect(s, app.staff("a"))
  Nil
}

fn shell(
  name: String,
) -> #(
  context.Builder(context.Root(String), port.Memory(Nil)),
  storage.Table(storage.Whole(storage.Record), String, String),
  workflow.Workflow(port.Memory(Nil)),
) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, rows) =
    storage.records(ctx, "rows", key_column: "id", fields: columns.text("v"))
  let #(ctx, put) =
    workflow.at(
      ctx,
      "put",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let member =
    workflow.define(
      put,
      storage.rows(
        load: fn(k) { data.get(rows, k) },
        project: fn(_) { #(Nil, Nil) },
        save: fn(cell, _, _) { [data.put(cell, "x")] },
      ),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(_, _, _) { [] },
    )
  #(ctx, rows, member)
}

fn always(_) {
  data.yield(Nil)
}

fn fine(_) {
  True
}

pub fn build_rejections_test() -> Nil {
  let #(ctx, rows, member) = shell("rejects")
  let ctx = context.workflow(ctx, member)
  let assert Error(context.Unguarded("empty")) =
    ctx
    |> context.invariant("empty", always, fine, [])
    |> context.build
  // A table declared on a builder value this one does not derive from.
  let #(_, stray) =
    storage.records(ctx, "stray", key_column: "id", fields: columns.text("v"))
  let assert Error(context.UndeclaredGuard("stray_rule", "stray")) =
    ctx
    |> context.invariant("stray_rule", always, fine, [storage.by_key(stray)])
    |> context.build
  // A table of another context, even with the same name.
  let #(elsewhere, foreign, _) = shell("rejects")
  let _ = elsewhere
  let assert Error(context.UndeclaredGuard("foreign_rule", "rows")) =
    ctx
    |> context.invariant("foreign_rule", always, fine, [storage.by_key(foreign)])
    |> context.build
  // Same Gleam type, another durable format than the root's.
  let shouty =
    codec.custom(format: "shouty", encode: string.uppercase, decode: fn(s) {
      Ok(string.lowercase(s))
    })
  let #(ctx, loud) = storage.table(ctx, "loud", shouty, codec.text)
  let assert Error(context.GuardFormat("loud_rule", "loud")) =
    ctx
    |> context.invariant("loud_rule", always, fine, [storage.by_key(loud)])
    |> context.build
  let assert Error(context.Duplicate("twice")) =
    ctx
    |> context.invariant("twice", always, fine, [storage.by_key(rows)])
    |> context.invariant("twice", always, fine, [storage.by_key(rows)])
    |> context.build
  let assert Error(context.InvalidName("Bad name")) =
    ctx
    |> context.invariant("Bad name", always, fine, [storage.by_key(rows)])
    |> context.build
  let assert Ok(_) =
    ctx
    |> context.invariant("ok", always, fine, [storage.by_key(rows)])
    |> context.build
  Nil
}

pub fn undecodable_root_is_a_fault_test() -> Nil {
  // A root codec that shares the guard's format but rejects what it wrote.
  let strict =
    codec.custom(format: "text", encode: fn(s) { s }, decode: fn(s) {
      case s {
        "bad" -> Error(Nil)
        _ -> Ok(s)
      }
    })
  let ctx = context.rooted("strict", strict)
  let #(ctx, rows) = storage.table(ctx, "rows", codec.text, codec.text)
  let #(ctx, put) =
    workflow.apart(
      ctx,
      "put",
      identity: codec.text,
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        put,
        storage.rows(
          load: fn(k) { data.get(rows, k) },
          project: fn(_) { #(Nil, Nil) },
          save: fn(cell, _, _) { [data.put(cell, "x")] },
        ),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.invariant("strict_rule", always, fine, [storage.by_key(rows)])
    |> context.build
  let s = runtime.memory(definition, Nil)
  let assert Ok(#(s, runtime.Accepted(Nil))) = runtime.submit(s, "ok", put, "a")
  let assert Error(error.Invalid("rows")) = runtime.submit(s, "no", put, "bad")
  let assert Ok(None) = runtime.audit(s, "no")
  Nil
}
