//// Minimal reproductions behind FRICTION.md: `gleam run -m ledger_probes`.
//// Each probe asserts the behaviour it documents, so a library change that
//// fixes one makes this module fail loudly at that probe.

import folio/codec
import folio/context
import folio/error
import folio/port.{type Memory, type Port}
import folio/runtime
import folio/workflow
import gleam/dict
import gleam/io
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import ledger
import ledger/memory
import ledger/moment
import ledger/policy
import ledger/scenario
import ledger/wire.{Issue, OpenAccount, Pay}

/// One number, whatever the command or the change.
fn tally() -> Port(Memory(Int), String, Int, Nil, change) {
  port.memory(load: fn(n, _) { #(n, Nil) }, save: fn(_, s) { s.after })
}

/// F-slot (fixed): a deadline is of the workflow it was declared for. Another
/// one of the same command that disarms it faults in its first turn.
fn foreign_disarm() -> Nil {
  let ctx = context.rooted("probe_slot", codec.text)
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
  let #(ctx, due) = workflow.deadline(ctx, "due", of: start, to: fire)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        fire,
        tally(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, 1) },
        evolve: fn(n, d) { n + d },
        react: fn(_, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        start,
        tally(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, 0) },
        evolve: fn(n, _) { n },
        react: fn(s, t) {
          [
            workflow.arm(
              due,
              s.command,
              due: timestamp.add(t, duration.milliseconds(10)),
            ),
          ]
        },
      ),
    )
    |> context.workflow(
      workflow.define(
        stop,
        tally(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, 0) },
        evolve: fn(n, _) { n },
        react: fn(_, _) { [workflow.disarm(due)] },
      ),
    )
    |> context.build
  let s = runtime.memory(definition, 0)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "start", start, "a")
  let assert Error(error.Mismatch("deadline due of start")) =
    runtime.submit(s, "stop", stop, "a")
  io.println("probe slot: disarm from another workflow was refused")
}

/// F-delivery (fixed): a delivered deadline returns what its target
/// recorded, and its turn is audited by work ID.
fn delivery_outcome() -> Nil {
  let assert Ok(app) = ledger.new(memory.ports())
  let s = runtime.checked(runtime.memory(app.definition, dict.new()))
  let assert Ok(#(s, _)) =
    runtime.submit(s, "open", app.credit, OpenAccount("a", 100))
  let assert Ok(#(s, _)) =
    runtime.submit(s, "issue", app.invoice, Issue("a", "1", 10, 5))
  let assert Ok(#(s, runtime.Accepted(_))) =
    runtime.submit(s, "pay", app.payment, Pay("a", "1", "p", 10))
  let assert Ok(s) = runtime.at(s, moment.timestamp(5))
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
  let assert Ok(runtime.Reproduced) =
    runtime.replay_delivery(s, runtime.id(ticket))
  io.println(
    "probe delivery: a refused deadline returned Refused(Settled), and audit_delivery found it by work id",
  )
}

/// F-codec: a refusal whose codec cannot decode it is not a refusal but a
/// fault at decision time. Nothing ties encode and decode together.
fn lossy_refusal() -> Nil {
  let ctx = context.rooted("probe_codec", codec.text)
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
        tally(),
        decide: fn(_, _, _, _) { workflow.Refuse(#("over_limit", 900)) },
        evolve: fn(n, d) { n + d },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  let assert Error(error.Invalid("refusal of refuse")) =
    runtime.submit(runtime.memory(definition, 0), "x", address, "a")
  io.println("probe codec: a non-round-tripping refusal became Invalid fault")
}

/// F-unregistered (fixed): declaring an address registers it, so a deadline
/// target with no workflow defined is refused at build with Undefined.
fn unregistered_target() -> Nil {
  let ctx = context.rooted("probe_target", codec.text)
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
  let #(ctx, due) = workflow.deadline(ctx, "due", of: start, to: target)
  let assert Error(context.Undefined("target")) =
    ctx
    |> context.workflow(
      workflow.define(
        start,
        tally(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, 1) },
        evolve: fn(n, d) { n + d },
        react: fn(_, t) {
          [
            workflow.arm(
              due,
              "x",
              due: timestamp.add(t, duration.milliseconds(1)),
            ),
          ]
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
  unregistered_target()
}
