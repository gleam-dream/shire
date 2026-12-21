//// Minimal reproductions behind FRICTION.md: `gleam run -m ledger_probes`.
//// Each probe asserts the behaviour it documents, so a library change that
//// fixes one makes this module fail loudly at that probe.

import folio/codec
import folio/columns
import folio/context
import folio/data
import folio/error
import folio/runtime
import folio/storage
import folio/workflow
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import ledger
import ledger/policy
import ledger/scenario
import ledger/wire.{Issue, OpenAccount, Pay}

/// F-slot: a slot is owned by the arming instance. Another workflow at the
/// same root disarming the same slot name is accepted and changes nothing.
fn foreign_disarm() -> Nil {
  let ctx = context.rooted("probe_slot", codec.text)
  let #(ctx, hits) = storage.table(ctx, "hits", codec.text, codec.integer)
  let #(ctx, fire) =
    workflow.at(
      ctx,
      "fire",
      key: fn(c) { c },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, start) =
    workflow.at(
      ctx,
      "start",
      key: fn(c) { c },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, stop) =
    workflow.at(
      ctx,
      "stop",
      key: fn(c) { c },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        fire,
        storage.value(hits, fn(c) { c }, 0),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, 1) },
        evolve: fn(n, d) { n + d },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        start,
        storage.value(hits, fn(c) { c }, 0),
        decide: fn(_, _, id, _) { workflow.Accept(Nil, #(id, 0)) },
        evolve: fn(n, _) { n },
        react: fn(_, d: #(String, Int), t) {
          [workflow.arm(fire, d.0, slot: "due", due: t + 10)]
        },
      ),
    )
    |> context.workflow(
      workflow.define(
        stop,
        storage.value(hits, fn(c) { c }, 0),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, 0) },
        evolve: fn(n, _) { n },
        react: fn(_, _, _) { [workflow.disarm("due")] },
      ),
    )
    |> context.build
  let s = runtime.memory(definition, Nil)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "start", start, "a")
  let assert Ok(s) = runtime.at(s, 1)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "stop", stop, "a")
  let assert Ok(s) = runtime.at(s, 10)
  let assert Ok([_]) = runtime.ready(s, 10)
  io.println("probe slot: disarm from another workflow was a silent no-op")
}

/// F-delivery (fixed): a delivered deadline returns what its target
/// recorded, and its turn is audited by work ID.
fn delivery_outcome() -> Nil {
  let assert Ok(app) = ledger.new("probe_delivery")
  let s = runtime.memory(app.definition, Nil)
  let assert Ok(#(s, _)) =
    runtime.submit(s, "open", app.credit, OpenAccount("a", 100))
  let assert Ok(#(s, _)) =
    runtime.submit(s, "issue", app.invoice, Issue("a", "1", 10, 5))
  let assert Ok(#(s, runtime.Accepted(_))) =
    runtime.submit(s, "pay", app.payment, Pay("a", "1", "p", 10))
  let assert Ok(s) = runtime.at(s, 5)
  let assert Ok([ticket]) = runtime.ready(s, 10)
  // The collection turn refuses: the invoice was paid.
  let assert Ok(#(s, runtime.Recorded("collection", refused))) =
    runtime.deliver(s, ticket)
  let assert runtime.Refused(policy.Settled) = scenario.collected(refused)
  let id = runtime.id(ticket)
  let assert Ok(Some(audit)) = runtime.audit_delivery(s, id)
  let assert True = audit.recorded == runtime.Recorded("collection", refused)
  // Submissions and deliveries are audited apart.
  let assert Ok(None) = runtime.audit(s, id)
  let assert Ok(runtime.Reproduced) = runtime.replay_delivery(s, ticket)
  io.println(
    "probe delivery: a refused deadline returned Refused(Settled), and audit_delivery found it by work id",
  )
}

/// F-codec: a refusal whose codec cannot decode it is not a refusal but a
/// fault at decision time. Nothing ties encode and decode together.
fn lossy_refusal() -> Nil {
  let ctx = context.rooted("probe_codec", codec.text)
  let #(ctx, rows) = storage.table(ctx, "rows", codec.text, codec.integer)
  let reason =
    codec.custom(
      format: "probe.reason.v1",
      encode: fn(r: #(String, Int)) { r.0 },
      decode: fn(s) { Ok(#(s, 0)) },
    )
  let #(ctx, address) =
    workflow.at(
      ctx,
      "refuse",
      key: fn(c) { c },
      command: codec.text,
      answer: codec.unit,
      refusal: reason,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        address,
        storage.value(rows, fn(c) { c }, 0),
        decide: fn(_, _, _, _) { workflow.Refuse(#("over_limit", 900)) },
        evolve: fn(n, d) { n + d },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.build
  let assert Error(error.Invalid("probe.reason.v1")) =
    runtime.submit(runtime.memory(definition, Nil), "x", address, "a")
  io.println("probe codec: a non-round-tripping refusal became Invalid fault")
}

/// F-history: a bounded group read turns a growing history into a fault.
/// Once an account has more rows than the bound, every issue faults.
fn bounded_history() -> Nil {
  let ctx = context.rooted("probe_history", codec.text)
  let #(ctx, parents) =
    storage.records(
      ctx,
      "parents",
      key_column: "id",
      fields: columns.integer("n"),
    )
  let #(ctx, items) =
    storage.children(
      ctx,
      "items",
      group_column: "parent_id",
      parent: parents,
      key_column: "id",
      fields: columns.integer("n"),
    )
  let #(ctx, add) =
    workflow.under(
      ctx,
      "add",
      part: codec.text,
      key: fn(c: #(String, String)) { c },
      command: codec.pair(codec.text, codec.text),
      answer: codec.integer,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        add,
        storage.rows(
          load: fn(c: #(String, String)) {
            use parent <- data.read(data.get(parents, c.0))
            use all <- data.read(data.at_most(data.within(items, c.0), 2))
            use item <- data.read(data.get(data.within(items, c.0), c.1))
            data.yield(#(parent, all, item))
          },
          project: fn(rows) { #(Nil, list.length(rows.1)) },
          save: fn(rows, _, n) { [data.put(rows.0, n), data.put(rows.2, n)] },
        ),
        decide: fn(_, count, _, _) { workflow.Accept(count, count + 1) },
        evolve: fn(s, _) { s },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.build
  let s = runtime.memory(definition, Nil)
  let assert Ok(#(s, _)) = runtime.submit(s, "1", add, #("p", "1"))
  let assert Ok(#(s, _)) = runtime.submit(s, "2", add, #("p", "2"))
  let assert Ok(#(s, _)) = runtime.submit(s, "3", add, #("p", "3"))
  let assert Error(error.ReadLimit("items", 2)) =
    runtime.submit(s, "4", add, #("p", "4"))
  io.println(
    "probe history: the fourth row turned every later turn into ReadLimit",
  )
}

/// F-unregistered (fixed): declaring an address registers it, so a deadline
/// target with no workflow defined is refused at build with Undefined.
fn unregistered_target() -> Nil {
  let ctx = context.rooted("probe_target", codec.text)
  let #(ctx, rows) = storage.table(ctx, "rows", codec.text, codec.integer)
  let #(ctx, target) =
    workflow.at(
      ctx,
      "target",
      key: fn(c) { c },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, start) =
    workflow.at(
      ctx,
      "start",
      key: fn(c) { c },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Error(context.Undefined("target")) =
    ctx
    |> context.workflow(
      workflow.define(
        start,
        storage.value(rows, fn(c) { c }, 0),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, 1) },
        evolve: fn(n, d) { n + d },
        react: fn(_, _, t) {
          [workflow.arm(target, "x", slot: "due", due: t + 1)]
        },
      ),
    )
    |> context.build
  io.println(
    "probe target: a deadline target with no workflow was refused at build with Undefined(\"target\")",
  )
}

pub fn main() -> Nil {
  foreign_disarm()
  delivery_outcome()
  lossy_refusal()
  bounded_history()
  unregistered_target()
}
