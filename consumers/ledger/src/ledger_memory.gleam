//// Memory entry point: `gleam run -m ledger_memory`. Runs the scenario on
//// the reference store, a fixed schedule with lost replies and duplicate
//// deadline deliveries, and replays explored schedules on fresh stores.

import folio/codec.{type Codec}
import folio/port
import folio/runtime
import folio/simulation as sim
import gleam/int
import gleam/io
import gleam/list
import ledger.{type Ledger}
import ledger/policy.{
  Cancelled, Current, Open, OutOfStep, OverLimit, Overdue, Reminded,
}
import ledger/scenario
import ledger/wire.{
  Cancel, Collect, Issue, IssuedWithin, MarkOverdue, OpenAccount, Pay, Released,
  Reopen, SetLimit,
}

/// A recorded outcome decoded with its address's codecs, beside the name
/// of the workflow that recorded it.
fn decoded(
  recorded: runtime.Recorded,
  answer: Codec(a),
  refusal: Codec(r),
) -> #(String, runtime.Outcome(a, r)) {
  let outcome = case recorded.outcome {
    runtime.Accepted(text) -> {
      let assert Ok(value) = codec.decode(answer, text)
      runtime.Accepted(value)
    }
    runtime.Refused(text) -> {
      let assert Ok(reason) = codec.decode(refusal, text)
      runtime.Refused(reason)
    }
    runtime.Owed -> runtime.Owed
    runtime.ReferenceViolation(table) -> runtime.ReferenceViolation(table)
    runtime.InvariantViolation(name) -> runtime.InvariantViolation(name)
  }
  #(recorded.workflow, outcome)
}

fn fresh(app: Ledger(port.Memory(Nil))) -> runtime.Store(port.Memory(Nil)) {
  let assert Ok(#(s, runtime.Accepted(300))) =
    runtime.submit(
      runtime.memory(app.definition, Nil),
      "open",
      app.credit,
      OpenAccount("acme", 300),
    )
  s
}

fn requests(app: Ledger(port.Memory(Nil))) -> List(sim.Request(Nil)) {
  [
    sim.request("a", app.invoice, Issue("acme", "a", 100, 5)),
    sim.request("b", app.invoice, Issue("acme", "b", 150, 8)),
    sim.request("c", app.invoice, Issue("acme", "c", 120, 3)),
    sim.request("pay-a", app.payment, Pay("acme", "a", "p1", 100)),
    sim.request("pay-b", app.payment, Pay("acme", "b", "p2", 200)),
    sim.request("cancel-c", app.invoice, Cancel("acme", "c")),
    sim.request("limit", app.credit, SetLimit("acme", 200)),
    sim.request("again", app.invoice, Issue("acme", "d", 90, 2)),
    // Forgetful: never reads the account's other invoices.
    sim.request("reopen-c", app.reopen, Reopen("acme", "c")),
  ]
}

/// A hand-written schedule: the issue's reply is lost and it is retried,
/// the due deadline is delivered twice, the overdue step fires after grace.
fn fixed(app: Ledger(port.Memory(Nil))) -> Nil {
  let issue = sim.request("x", app.invoice, Issue("acme", "x", 100, 10))
  let schedule = [
    sim.DropReply(issue),
    sim.Submit(issue),
    sim.Speculate(sim.request("y", app.invoice, Issue("acme", "y", 250, 10))),
    sim.Advance(10),
    sim.Redeliver(0),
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
  // What each stage saved, read back after the schedule's prefix up to it.
  let saved = fn(steps) {
    let assert Ok(prefix) = sim.run(fresh(app), list.take(schedule, steps))
    let invoice = scenario.invoice(prefix.store, app, "acme", "x")
    #(invoice.status, invoice.stage)
  }
  let assert #(Open, Current) = saved(3)
  let assert #(Open, Reminded) = saved(5)
  let assert #(Open, Overdue) = saved(7)
  let assert #(Open, Overdue) = saved(8)
  // The speculative issue left no row behind.
  let assert #(100, 300) = scenario.within_limit(run.store, app, "acme")
  let assert [
    sim.Frame(_, sim.Lost("x"), _),
    sim.Frame(_, sim.Answer("x", issued), _),
    sim.Frame(_, sim.Tentative("y", over), _),
    sim.Frame(10, sim.Advanced, [_]),
    sim.Frame(10, sim.Delivered(_, reminded), []),
    sim.Frame(1010, sim.Advanced, [_]),
    sim.Frame(1010, sim.Delivered(_, overdue), []),
    sim.Frame(1010, sim.Answer("late", late), []),
  ] = run.trace
  let assert #("invoice", runtime.Accepted(IssuedWithin(200))) =
    decoded(issued, wire.invoice_answer(), wire.refusal())
  let assert #("invoice", runtime.Refused(OverLimit(100, 300))) =
    decoded(over, wire.invoice_answer(), wire.refusal())
  let assert #("collection", runtime.Refused(OutOfStep)) =
    decoded(late, wire.stage(), wire.refusal())
  // The deadlines' own outcomes: the duplicate delivered once, then overdue.
  let assert "collection" = reminded.workflow
  let assert runtime.Accepted(Reminded) = scenario.collected(reminded.outcome)
  let assert "collection" = overdue.workflow
  let assert runtime.Accepted(Overdue) = scenario.collected(overdue.outcome)
  Nil
}

/// The negative control: reopening a cancelled invoice does not read the
/// account's other invoices. Without the invariant it breaks the limit;
/// with it the turn is refused durably and replays.
fn forgetful_reopen() -> Nil {
  let setup = fn(app: Ledger(port.Memory(Nil))) {
    let assert Ok(#(s, runtime.Accepted(300))) =
      runtime.submit(
        runtime.memory(app.definition, Nil),
        "open",
        app.credit,
        OpenAccount("acme", 300),
      )
    let assert Ok(#(s, runtime.Accepted(IssuedWithin(100)))) =
      runtime.submit(s, "a", app.invoice, Issue("acme", "a", 200, 50))
    let assert Ok(#(s, runtime.Accepted(Released(200)))) =
      runtime.submit(s, "cancel-a", app.invoice, Cancel("acme", "a"))
    let assert Ok(#(s, runtime.Accepted(IssuedWithin(100)))) =
      runtime.submit(s, "b", app.invoice, Issue("acme", "b", 200, 50))
    s
  }
  let assert Ok(control) = ledger.without_invariant("ledger")
  let assert Ok(#(s, runtime.Accepted(200))) =
    runtime.submit(
      setup(control),
      "reopen",
      control.reopen,
      Reopen("acme", "a"),
    )
  let assert 400 = scenario.open_total(s, control, "acme")
  let assert Ok(app) = ledger.new("ledger")
  let s = setup(app)
  let assert Ok(#(s, runtime.InvariantViolation("credit_limit"))) =
    runtime.submit(s, "reopen", app.reopen, Reopen("acme", "a"))
  let assert #(200, 300) = scenario.within_limit(s, app, "acme")
  let assert Cancelled = scenario.invoice(s, app, "acme", "a").status
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "reopen")
  // Paying b frees room; the duplicate still returns the recorded breach.
  let assert Ok(#(s, runtime.Accepted(_))) =
    runtime.submit(s, "pay-b", app.payment, Pay("acme", "b", "p", 200))
  let assert Ok(#(s, runtime.InvariantViolation("credit_limit"))) =
    runtime.submit(s, "reopen", app.reopen, Reopen("acme", "a"))
  let assert Ok(#(s, runtime.Accepted(200))) =
    runtime.submit(s, "reopen-2", app.reopen, Reopen("acme", "a"))
  let assert #(200, 300) = scenario.within_limit(s, app, "acme")
  io.println(
    "memory: forgetful reopen broke the limit without the invariant (open 400 > 300) and was refused with InvariantViolation(credit_limit) with it",
  )
}

pub fn main() -> Nil {
  let assert Ok(app) = ledger.new("ledger")
  let _ =
    scenario.run(runtime.memory(app.definition, Nil), app, 0, scenario.memory())
  io.println("memory: scenario passed")
  fixed(app)
  io.println("memory: fixed schedule replayed with identical trace")
  forgetful_reopen()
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
