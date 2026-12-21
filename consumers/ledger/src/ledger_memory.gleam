//// Memory entry point: `gleam run -m ledger_memory`. Runs the scenario on
//// the reference store, a fixed schedule with lost replies and duplicate
//// deadline deliveries, and replays explored schedules on fresh stores.

import folio
import folio/runtime
import folio/simulation as sim
import gleam/int
import gleam/io
import gleam/list
import ledger.{type Ledger}
import ledger/policy.{Overdue}
import ledger/scenario
import ledger/wire.{
  Cancel, Collect, Issue, MarkOverdue, OpenAccount, Pay, SetLimit,
}

fn fresh(app: Ledger) -> runtime.Store(folio.Memory) {
  let assert Ok(#(s, folio.Accepted(300))) =
    runtime.submit(
      runtime.memory(app.definition),
      "open",
      0,
      app.credit,
      OpenAccount("acme", 300),
    )
  s
}

fn requests(app: Ledger) -> List(sim.Request) {
  [
    sim.request("a", app.invoice, Issue("acme", "a", 100, 5)),
    sim.request("b", app.invoice, Issue("acme", "b", 150, 8)),
    sim.request("c", app.invoice, Issue("acme", "c", 120, 3)),
    sim.request("pay-a", app.payment, Pay("acme", "a", "p1", 100)),
    sim.request("pay-b", app.payment, Pay("acme", "b", "p2", 200)),
    sim.request("cancel-c", app.invoice, Cancel("acme", "c")),
    sim.request("limit", app.credit, SetLimit("acme", 200)),
    sim.request("again", app.invoice, Issue("acme", "d", 90, 2)),
  ]
}

/// A hand-written schedule: the issue's reply is lost and it is retried,
/// the due deadline is delivered twice, the overdue step fires after grace.
fn fixed(app: Ledger) -> Nil {
  let issue = sim.request("x", app.invoice, Issue("acme", "x", 100, 10))
  let schedule = [
    sim.DropReply(issue),
    sim.Submit(issue),
    sim.Speculate(sim.request("y", app.invoice, Issue("acme", "y", 250, 10))),
    sim.Advance(10),
    sim.Duplicate(0),
    sim.Advance(ledger.grace),
    sim.Deliver(0),
    sim.Submit(sim.request(
      "late",
      app.collection,
      Collect("acme", "x", MarkOverdue),
    )),
  ]
  let assert Ok(run) = sim.run(fresh(app), schedule)
  let assert Ok(again) = sim.run(fresh(app), schedule)
  let assert True = run.trace == again.trace
  let assert Overdue = scenario.invoice(run.store, app, "acme", "x").stage
  // The speculative issue left no row behind.
  let assert #(100, 300) = scenario.within_limit(run.store, app, "acme")
  let assert [
    sim.Frame(_, sim.Lost("x"), _),
    sim.Frame(_, sim.Answer("x", "Accepted(IssuedWithin(200))"), _),
    sim.Frame(_, sim.Tentative("y", "Refused(OverLimit(100, 300))"), _),
    sim.Frame(10, sim.Advanced, [_]),
    sim.Frame(10, sim.Delivered(_), []),
    sim.Frame(1010, sim.Advanced, [_]),
    sim.Frame(1010, sim.Delivered(_), []),
    sim.Frame(1010, sim.Answer("late", "Refused(OutOfStep)"), []),
  ] = run.trace
  Nil
}

pub fn main() -> Nil {
  let assert Ok(app) = ledger.new("ledger")
  let _ = scenario.run(runtime.memory(app.definition), app)
  io.println("memory: scenario passed")
  fixed(app)
  io.println("memory: fixed schedule replayed with identical trace")
  let seeds =
    int.range(from: 0, to: 300, with: [], run: fn(acc, i) { [i, ..acc] })
  list.each(seeds, fn(seed) {
    let assert Ok(run) = sim.explore(fresh(app), requests(app), seed, 80)
    let assert Ok(replay) = sim.run(fresh(app), run.schedule)
    let assert True = run.trace == replay.trace as int.to_string(seed)
    let _ = scenario.within_limit(run.store, app, "acme")
    let _ = scenario.within_limit(replay.store, app, "acme")
    Nil
  })
  io.println(
    "memory: "
    <> int.to_string(list.length(seeds))
    <> " explored schedules replayed and kept open total within limit",
  )
}
