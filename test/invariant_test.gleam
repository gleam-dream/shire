import crew
import folio
import folio/codec
import folio/columns
import folio/context
import folio/data
import folio/error
import folio/mapping
import folio/runtime
import folio/storage
import folio/workflow
import gleam/option.{None, Some}
import gleam/string

fn opened(app: crew.Crew, cap: Int) -> runtime.Store(folio.Memory) {
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(runtime.memory(app.definition), "open-a", 0, app.open, #(
      "a",
      cap,
    ))
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "open-b", 0, app.open, #("b", cap))
  s
}

fn trace(s: runtime.Store(m), id: String) -> String {
  let assert Ok(Some(audit)) = folio.audit(s, id)
  audit.trace
}

pub fn pass_is_recorded_and_replayed_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let s = opened(app, 2)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "ann", 1, app.join, #("a", "ann"))
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "bob", 1, app.join, #("a", "bob"))
  let assert Ok(2) = runtime.inspect(s, app.staff("a"))
  // The post-write observations are part of the trace: two staff seen.
  let assert True =
    string.contains(trace(s, "bob"), "\"invariants\":")
    && string.contains(trace(s, "bob"), "\"count\":true")
  let assert Ok(folio.Reproduced) = folio.replay(s, "bob")
  Nil
}

pub fn breach_is_durable_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let s = opened(app, 1)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "ann", 1, app.join, #("a", "ann"))
  let assert Ok([_]) = runtime.ready(s, 1, 10)
  let assert Ok(#(s, folio.InvariantViolation("within_capacity"))) =
    runtime.submit(s, "bob", 2, app.join, #("a", "bob"))
  // Domain edits and effects were discarded: one row, one queued note.
  let assert Ok(1) = runtime.inspect(s, app.staff("a"))
  let assert Ok([_]) = runtime.ready(s, 2, 10)
  let assert Ok(folio.Reproduced) = folio.replay(s, "bob")
  // The breach is recorded with its observations.
  let assert True = string.contains(trace(s, "bob"), "\"invariants\":")
  // A duplicate returns the same outcome, even once it would now pass.
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "raise", 3, app.open, #("a", 5))
  let assert Ok(#(s, folio.InvariantViolation("within_capacity"))) =
    runtime.submit(s, "bob", 4, app.join, #("a", "bob"))
  let assert Error(error.ReusedId) =
    runtime.submit(s, "bob", 4, app.join, #("a", "cid"))
  // A fresh ID is decided again against the new capacity.
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "bob-again", 5, app.join, #("a", "bob"))
  let assert Ok(2) = runtime.inspect(s, app.staff("a"))
  Nil
}

pub fn lowering_the_capacity_is_checked_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let s = opened(app, 2)
  let assert Ok(#(s, _)) = runtime.submit(s, "ann", 1, app.join, #("a", "ann"))
  let assert Ok(#(s, _)) = runtime.submit(s, "bob", 1, app.join, #("a", "bob"))
  // The workflow writes only the shift row: guarded by key.
  let assert Ok(#(s, folio.InvariantViolation("within_capacity"))) =
    runtime.submit(s, "shrink", 2, app.open, #("a", 1))
  let assert Ok(#(_, folio.Accepted(Nil))) =
    runtime.submit(s, "keep", 2, app.open, #("a", 2))
  Nil
}

pub fn cross_root_apart_write_is_checked_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let s = opened(app, 1)
  let assert Ok(#(s, _)) = runtime.submit(s, "ann", 1, app.join, #("a", "ann"))
  let assert Ok(#(s, _)) = runtime.submit(s, "bob", 1, app.join, #("b", "bob"))
  // Leaving a is fine, arriving on a full b is not: neither row moves.
  let assert Ok(#(s, folio.InvariantViolation("within_capacity"))) =
    runtime.submit(s, "move", 2, app.move, #("ann", #("a", "b")))
  let assert Ok(1) = runtime.inspect(s, app.staff("a"))
  let assert Ok(1) = runtime.inspect(s, app.staff("b"))
  let assert Ok(folio.Reproduced) = folio.replay(s, "move")
  let assert Ok(#(s, _)) = runtime.submit(s, "go", 3, app.leave, #("b", "bob"))
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "move-2", 4, app.move, #("ann", #("a", "b")))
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
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "invite", 1, app.invite, #("a", "ann"))
  let assert Ok([ticket]) = runtime.ready(s, 1, 10)
  let assert Ok(#(s, folio.Delivered("join", breach))) =
    runtime.deliver(s, ticket, 1)
  let assert folio.InvariantViolation("within_capacity") = breach
  let assert Ok([]) = runtime.ready(s, 1, 10)
  let assert Ok(0) = runtime.inspect(s, app.staff("a"))
  let assert Ok(folio.Reproduced) = folio.replay_delivery(s, ticket)
  // Redelivery reuses the receipt.
  let assert Ok(#(_, folio.Delivered("join", again))) =
    runtime.deliver(s, ticket, 2)
  let assert True = again == breach
  Nil
}

pub fn untouched_turn_runs_no_check_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let s = opened(app, 0)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "note", 1, app.note, #("hello", "world"))
  let assert False = string.contains(trace(s, "note"), "invariants")
  // A refusal writes nothing, so it is not checked either.
  let assert Ok(#(s, folio.Refused("not on shift"))) =
    runtime.submit(s, "leave", 1, app.leave, #("a", "nobody"))
  let assert False = string.contains(trace(s, "leave"), "invariants")
  // A rule that panics if it is ever asked: only guarded writes ask it.
  let ctx = context.rooted("lazy", codec.text)
  let rows = storage.records(ctx, "rows", "id", columns.text("v"))
  let other = storage.table(ctx, "other", codec.text, codec.text)
  let put =
    workflow.at(ctx, "put", fn(k) { k }, codec.text, codec.unit, codec.unit)
  let assert Ok(definition) =
    ctx
    |> context.storage([storage.define(rows), storage.define(other)])
    |> context.workflow(
      workflow.define(
        put,
        mapping.rows(
          load: fn(k) { data.get(other, k) },
          project: fn(_) { #(Nil, Nil) },
          save: fn(cell, _, _) { [data.put(cell, "x")] },
        ),
        decide: fn(_, _, _, _) { folio.Accept(Nil, Nil) },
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
  let assert Ok(#(_, folio.Accepted(Nil))) =
    runtime.submit(runtime.memory(definition), "x", 0, put, "k")
  Nil
}

pub fn negative_control_test() -> Nil {
  // The same forgetful workflows without the invariant overfill a shift.
  let assert Ok(app) = crew.new("crew", False)
  let s = opened(app, 1)
  let assert Ok(#(s, _)) = runtime.submit(s, "ann", 1, app.join, #("a", "ann"))
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "bob", 2, app.join, #("a", "bob"))
  let assert Ok(2) = runtime.inspect(s, app.staff("a"))
  Nil
}

fn shell(
  name: String,
) -> #(
  context.Builder(folio.Root(String)),
  data.Table(String, String),
  workflow.Workflow,
) {
  let ctx = context.rooted(name, codec.text)
  let rows = storage.records(ctx, "rows", "id", columns.text("v"))
  let put =
    workflow.at(ctx, "put", fn(k) { k }, codec.text, codec.unit, codec.unit)
  let member =
    workflow.define(
      put,
      mapping.rows(
        load: fn(k) { data.get(rows, k) },
        project: fn(_) { #(Nil, Nil) },
        save: fn(cell, _, _) { [data.put(cell, "x")] },
      ),
      decide: fn(_, _, _, _) { folio.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(_, _, _) { [] },
    )
  #(ctx |> context.storage([storage.define(rows)]), rows, member)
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
  let assert Error(folio.Unguarded("empty")) =
    ctx
    |> context.invariant("empty", always, fine, [])
    |> context.build
  // A table of this context that was never declared.
  let stray = storage.records(ctx, "stray", "id", columns.text("v"))
  let assert Error(folio.UndeclaredGuard("stray_rule", "stray")) =
    ctx
    |> context.invariant("stray_rule", always, fine, [storage.by_key(stray)])
    |> context.build
  // A table of another context, even with the same name.
  let #(elsewhere, foreign, _) = shell("rejects")
  let _ = elsewhere
  let assert Error(folio.UndeclaredGuard("foreign_rule", "rows")) =
    ctx
    |> context.invariant("foreign_rule", always, fine, [storage.by_key(foreign)])
    |> context.build
  // Same Gleam type, another durable format than the root's.
  let shouty =
    codec.Codec("shouty", string.uppercase, fn(s) { Ok(string.lowercase(s)) })
  let loud = storage.table(ctx, "loud", shouty, codec.text)
  let assert Error(folio.GuardFormat("loud_rule", "loud")) =
    ctx
    |> context.storage([storage.define(loud)])
    |> context.invariant("loud_rule", always, fine, [storage.by_key(loud)])
    |> context.build
  let assert Error(folio.Duplicate("twice")) =
    ctx
    |> context.invariant("twice", always, fine, [storage.by_key(rows)])
    |> context.invariant("twice", always, fine, [storage.by_key(rows)])
    |> context.build
  let assert Error(folio.InvalidName("Bad name")) =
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
    codec.Codec("text", fn(s) { s }, fn(s) {
      case s {
        "bad" -> Error(Nil)
        _ -> Ok(s)
      }
    })
  let ctx = context.rooted("strict", strict)
  let rows = storage.table(ctx, "rows", codec.text, codec.text)
  let put =
    workflow.apart(
      ctx,
      "put",
      codec.text,
      fn(k) { k },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.storage([storage.define(rows)])
    |> context.workflow(
      workflow.define(
        put,
        mapping.rows(
          load: fn(k) { data.get(rows, k) },
          project: fn(_) { #(Nil, Nil) },
          save: fn(cell, _, _) { [data.put(cell, "x")] },
        ),
        decide: fn(_, _, _, _) { folio.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.invariant("strict_rule", always, fine, [storage.by_key(rows)])
    |> context.build
  let s = runtime.memory(definition)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "ok", 0, put, "a")
  let assert Error(error.Invalid("rows")) =
    runtime.submit(s, "no", 0, put, "bad")
  let assert Ok(None) = folio.audit(s, "no")
  Nil
}
