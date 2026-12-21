//// Minimal reproductions behind FRICTION.md: `gleam run -m ledger_probes`.
//// Each probe asserts the behaviour it documents, so a library change that
//// fixes one makes this module fail loudly at that probe.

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
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import ledger
import ledger/policy
import ledger/scenario
import ledger/wire.{Issue, OpenAccount, Pay}

/// F-grandchild: a child of a child table compiles and is rejected at build
/// with InvalidParent naming the offending table.
fn grandchild() -> Nil {
  let ctx = context.rooted("probe_grandchild", codec.text)
  let accounts = storage.records(ctx, "accounts", "id", columns.integer("n"))
  let invoices =
    storage.children(
      ctx,
      "invoices",
      "account_id",
      accounts,
      "id",
      columns.integer("n"),
    )
  // `data.within` yields a Table(String, v), which `children` accepts.
  let payments =
    storage.children(
      ctx,
      "payments",
      "invoice_id",
      data.within(invoices, "acme"),
      "id",
      columns.integer("n"),
    )
  let address =
    workflow.at(ctx, "noop", fn(c) { c }, codec.text, codec.unit, codec.unit)
  let assert Error(folio.InvalidParent("payments")) =
    ctx
    |> context.storage([
      storage.define(accounts),
      storage.grouped(invoices),
      storage.grouped(payments),
    ])
    |> context.workflow(
      workflow.define(
        address,
        storage.value(accounts, fn(c) { c }, 0),
        decide: fn(_, _, _, _) { folio.Accept(Nil, 0) },
        evolve: fn(n, _) { n },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.build
  io.println("probe grandchild: build refused with InvalidParent(\"payments\")")
}

/// F-slot: a slot is owned by the arming instance. Another workflow at the
/// same root disarming the same slot name is accepted and changes nothing.
fn foreign_disarm() -> Nil {
  let ctx = context.rooted("probe_slot", codec.text)
  let hits = storage.table(ctx, "hits", codec.text, codec.integer)
  let fire =
    workflow.at(ctx, "fire", fn(c) { c }, codec.text, codec.unit, codec.unit)
  let start =
    workflow.at(ctx, "start", fn(c) { c }, codec.text, codec.unit, codec.unit)
  let stop =
    workflow.at(ctx, "stop", fn(c) { c }, codec.text, codec.unit, codec.unit)
  let assert Ok(definition) =
    ctx
    |> context.storage([storage.define(hits)])
    |> context.workflow(
      workflow.define(
        fire,
        storage.value(hits, fn(c) { c }, 0),
        decide: fn(_, _, _, _) { folio.Accept(Nil, 1) },
        evolve: fn(n, d) { n + d },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        start,
        storage.value(hits, fn(c) { c }, 0),
        decide: fn(_, _, id, _) { folio.Accept(Nil, #(id, 0)) },
        evolve: fn(n, _) { n },
        react: fn(_, d: #(String, Int), t) {
          [workflow.arm("due", t + 10, fire, d.0)]
        },
      ),
    )
    |> context.workflow(
      workflow.define(
        stop,
        storage.value(hits, fn(c) { c }, 0),
        decide: fn(_, _, _, _) { folio.Accept(Nil, 0) },
        evolve: fn(n, _) { n },
        react: fn(_, _, _) { [workflow.disarm("due")] },
      ),
    )
    |> context.build
  let s = runtime.memory(definition)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "start", start, "a")
  let assert Ok(s) = runtime.at(s, 1)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "stop", stop, "a")
  let assert Ok(s) = runtime.at(s, 10)
  let assert Ok([_]) = runtime.ready(s, 10)
  io.println("probe slot: disarm from another workflow was a silent no-op")
}

/// F-delivery (fixed): a delivered deadline returns what its target
/// recorded, and its turn is audited by work ID.
fn delivery_outcome() -> Nil {
  let assert Ok(app) = ledger.new("probe_delivery")
  let s = runtime.memory(app.definition)
  let assert Ok(#(s, _)) =
    runtime.submit(s, "open", app.credit, OpenAccount("a", 100))
  let assert Ok(#(s, _)) =
    runtime.submit(s, "issue", app.invoice, Issue("a", "1", 10, 5))
  let assert Ok(#(s, folio.Accepted(_))) =
    runtime.submit(s, "pay", app.payment, Pay("a", "1", "p", 10))
  let assert Ok(s) = runtime.at(s, 5)
  let assert Ok([ticket]) = runtime.ready(s, 10)
  // The collection turn refuses: the invoice was paid.
  let assert Ok(#(s, folio.Delivered("collection", refused))) =
    runtime.deliver(s, ticket)
  let assert folio.Refused(policy.Settled) = scenario.collected(refused)
  let id = folio.work_id(ticket)
  let assert Ok(Some(audit)) = runtime.audit_delivery(s, id)
  let assert True = audit.outcome == refused
  // Submissions and deliveries are audited apart.
  let assert Ok(None) = folio.audit(s, id)
  let assert Ok(folio.Reproduced) = folio.replay_delivery(s, ticket)
  io.println(
    "probe delivery: a refused deadline returned Refused(Settled), and audit_delivery found it by work id",
  )
}

/// F-codec: a refusal whose codec cannot decode it is not a refusal but a
/// fault at decision time. Nothing ties encode and decode together.
fn lossy_refusal() -> Nil {
  let ctx = context.rooted("probe_codec", codec.text)
  let rows = storage.table(ctx, "rows", codec.text, codec.integer)
  let reason =
    codec.Codec("probe.reason.v1", fn(r: #(String, Int)) { r.0 }, fn(s) {
      Ok(#(s, 0))
    })
  let address =
    workflow.at(ctx, "refuse", fn(c) { c }, codec.text, codec.unit, reason)
  let assert Ok(definition) =
    ctx
    |> context.storage([storage.define(rows)])
    |> context.workflow(
      workflow.define(
        address,
        storage.value(rows, fn(c) { c }, 0),
        decide: fn(_, _, _, _) { folio.Refuse(#("over_limit", 900)) },
        evolve: fn(n, d) { n + d },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.build
  let assert Error(error.Invalid("probe.reason.v1")) =
    runtime.submit(runtime.memory(definition), "x", address, "a")
  io.println("probe codec: a non-round-tripping refusal became Invalid fault")
}

/// F-history: a bounded group read turns a growing history into a fault.
/// Once an account has more rows than the bound, every issue faults.
fn bounded_history() -> Nil {
  let ctx = context.rooted("probe_history", codec.text)
  let parents = storage.records(ctx, "parents", "id", columns.integer("n"))
  let items =
    storage.children(
      ctx,
      "items",
      "parent_id",
      parents,
      "id",
      columns.integer("n"),
    )
  let add =
    workflow.under(
      ctx,
      "add",
      codec.text,
      fn(c: #(String, String)) { c },
      codec.pair(codec.text, codec.text),
      codec.integer,
      codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.storage([storage.define(parents), storage.grouped(items)])
    |> context.workflow(
      workflow.define(
        add,
        mapping.rows(
          load: fn(c: #(String, String)) {
            use parent <- data.read(data.get(parents, c.0))
            use all <- data.read(data.at_most(data.within(items, c.0), 2))
            use item <- data.read(data.get(data.within(items, c.0), c.1))
            data.yield(#(parent, all, item))
          },
          project: fn(rows) { #(Nil, list.length(rows.1)) },
          save: fn(rows, _, n) { [data.put(rows.0, n), data.put(rows.2, n)] },
        ),
        decide: fn(_, count, _, _) { folio.Accept(count, count + 1) },
        evolve: fn(s, _) { s },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.build
  let s = runtime.memory(definition)
  let assert Ok(#(s, _)) = runtime.submit(s, "1", add, #("p", "1"))
  let assert Ok(#(s, _)) = runtime.submit(s, "2", add, #("p", "2"))
  let assert Ok(#(s, _)) = runtime.submit(s, "3", add, #("p", "3"))
  let assert Error(error.ReadLimit("items", 2)) =
    runtime.submit(s, "4", add, #("p", "4"))
  io.println(
    "probe history: the fourth row turned every later turn into ReadLimit",
  )
}

/// F-unregistered: arming a deadline for an address that was never added
/// to the builder compiles and builds; every turn that arms it faults.
fn unregistered_target() -> Nil {
  let ctx = context.rooted("probe_target", codec.text)
  let rows = storage.table(ctx, "rows", codec.text, codec.integer)
  let target =
    workflow.at(ctx, "target", fn(c) { c }, codec.text, codec.unit, codec.unit)
  let start =
    workflow.at(ctx, "start", fn(c) { c }, codec.text, codec.unit, codec.unit)
  let assert Ok(definition) =
    ctx
    |> context.storage([storage.define(rows)])
    |> context.workflow(
      workflow.define(
        start,
        storage.value(rows, fn(c) { c }, 0),
        decide: fn(_, _, _, _) { folio.Accept(Nil, 1) },
        evolve: fn(n, d) { n + d },
        react: fn(_, _, t) { [workflow.arm("due", t + 1, target, "x")] },
      ),
    )
    |> context.build
  let assert Error(error.Mismatch("target")) =
    runtime.submit(runtime.memory(definition), "x", start, "a")
  io.println(
    "probe target: an unregistered deadline target built fine and faulted every turn",
  )
}

pub fn main() -> Nil {
  grandchild()
  foreign_disarm()
  delivery_outcome()
  lossy_refusal()
  bounded_history()
  unregistered_target()
}
