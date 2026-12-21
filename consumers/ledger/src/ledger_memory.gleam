//// Memory entry point: `gleam run -m ledger_memory`. Runs the scenario on
//// the reference store, a fixed schedule with lost replies and duplicate
//// deadline deliveries, and replays explored schedules on fresh stores.

import folio/error
import folio/port.{type Memory}
import folio/runtime
import folio/simulation as sim
import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, Some}
import gleam/string
import ledger.{type Ledger, type Ports, Ports}
import ledger/memory.{type Books}
import ledger/policy.{
  type Book, Account, Cancelled, Current, Open, OutOfStep, OverLimit, Overdue,
  Reminded, Standing,
}
import ledger/scenario
import ledger/wire.{
  Cancel, Collect, Issue, IssuedWithin, MarkOverdue, OpenAccount, Pay, Released,
  Reopen, SetLimit,
}

type Store =
  runtime.Store(Memory(Books))

type App =
  Ledger(Memory(Books))

/// Every run checks its ports.
fn store(app: App) -> Store {
  runtime.checked(runtime.memory(app.definition, dict.new()))
}

fn book(store: Store, account: String) -> Option(Book) {
  dict.get(runtime.data(store), account) |> option.from_result
}

/// The control: a `reopen` port that does not read the open total.
fn forgetful() -> Ports(Memory(Books)) {
  Ports(
    ..memory.ports(),
    reopen: memory.reopen(fn(books, c) {
      let standing = memory.standing(books, c.account)
      #(
        memory.invoice(books, c.account, c.invoice),
        Standing(..standing, open: 0),
      )
    }),
  )
}

fn fresh(app: App) -> Store {
  let assert Ok(#(s, runtime.Accepted(300))) =
    runtime.submit(store(app), "open", app.credit, OpenAccount("acme", 300))
  s
}

fn requests(app: App) -> List(sim.Request(Books)) {
  [
    sim.request("a", app.invoice, Issue("acme", "a", 100, 5)),
    sim.request("b", app.invoice, Issue("acme", "b", 150, 8)),
    sim.request("c", app.invoice, Issue("acme", "c", 120, 3)),
    sim.request("pay-a", app.payment, Pay("acme", "a", "p1", 100)),
    sim.request("pay-b", app.payment, Pay("acme", "b", "p2", 200)),
    sim.request("cancel-c", app.invoice, Cancel("acme", "c")),
    sim.request("limit", app.credit, SetLimit("acme", 200)),
    sim.request("again", app.invoice, Issue("acme", "d", 90, 2)),
    sim.request("reopen-c", app.reopen, Reopen("acme", "c")),
  ]
}

/// A hand-written schedule: the issue's reply is lost and it is retried,
/// the due deadline is delivered twice, the overdue step fires after grace.
fn fixed(app: App) -> Nil {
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
    let invoice = scenario.invoice(book(prefix.store, "acme"), "x")
    #(invoice.status, invoice.stage)
  }
  let assert #(Open, Current) = saved(3)
  let assert #(Open, Reminded) = saved(5)
  let assert #(Open, Overdue) = saved(7)
  let assert #(Open, Overdue) = saved(8)
  // The speculative issue left no row behind.
  let assert #(100, 300) = scenario.within_limit(book(run.store, "acme"))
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
  let answered = fn(recorded: runtime.Recorded) {
    let assert "invoice" = recorded.workflow
    scenario.decoded(recorded.outcome, wire.invoice_answer(), wire.refusal())
  }
  let assert runtime.Accepted(IssuedWithin(200)) = answered(issued)
  let assert runtime.Refused(OverLimit(100, 300)) = answered(over)
  let assert "collection" = late.workflow
  let assert runtime.Refused(OutOfStep) = scenario.collected(late.outcome)
  // The deadlines' own outcomes: the duplicate delivered once, then overdue.
  let assert "collection" = reminded.workflow
  let assert runtime.Accepted(Reminded) = scenario.collected(reminded.outcome)
  let assert "collection" = overdue.workflow
  let assert runtime.Accepted(Overdue) = scenario.collected(overdue.outcome)
  Nil
}

/// Reopening a cancelled invoice raises the open total, so it is refused
/// where it does not fit, durably. The control breaks the limit at the same
/// place.
fn reopening() -> Nil {
  let setup = fn(app: App) {
    let assert Ok(#(s, runtime.Accepted(IssuedWithin(100)))) =
      runtime.submit(fresh(app), "a", app.invoice, Issue("acme", "a", 200, 50))
    let assert Ok(#(s, runtime.Accepted(Released(200)))) =
      runtime.submit(s, "cancel-a", app.invoice, Cancel("acme", "a"))
    let assert Ok(#(s, runtime.Accepted(IssuedWithin(100)))) =
      runtime.submit(s, "b", app.invoice, Issue("acme", "b", 200, 50))
    s
  }
  let assert Ok(control) = ledger.new(forgetful())
  let assert Ok(#(s, runtime.Accepted(200))) =
    runtime.submit(
      setup(control),
      "reopen",
      control.reopen,
      Reopen("acme", "a"),
    )
  let assert Standing(Some(Account(300, 0)), 400) =
    memory.standing(runtime.data(s), "acme")
  let assert Ok(app) = ledger.new(memory.ports())
  let s = setup(app)
  let assert Ok(#(s, runtime.Refused(OverLimit(200, 300)))) =
    runtime.submit(s, "reopen", app.reopen, Reopen("acme", "a"))
  let assert #(200, 300) = scenario.within_limit(book(s, "acme"))
  let assert Cancelled = scenario.invoice(book(s, "acme"), "a").status
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "reopen")
  // Paying b frees room; the duplicate still returns the recorded refusal.
  let assert Ok(#(s, runtime.Accepted(_))) =
    runtime.submit(s, "pay-b", app.payment, Pay("acme", "b", "p", 200))
  let assert Ok(#(s, runtime.Refused(OverLimit(200, 300)))) =
    runtime.submit(s, "reopen", app.reopen, Reopen("acme", "a"))
  let assert Ok(#(s, runtime.Accepted(200))) =
    runtime.submit(s, "reopen-2", app.reopen, Reopen("acme", "a"))
  let assert #(200, 300) = scenario.within_limit(book(s, "acme"))
  io.println(
    "memory: reopen over the limit was refused with OverLimit(200, 300); without reading the total it broke the limit (open 400 > 300)",
  )
}

/// A schedule may name work that is not there, but no port may fail.
fn sound(frame: sim.Frame) -> Bool {
  case frame.observation {
    sim.Failed(error.Port(_)) -> False
    _ -> True
  }
}

pub fn main() -> Nil {
  let assert Ok(app) = ledger.new(memory.ports())
  let _ =
    runtime.memory(app.definition, dict.new())
    |> scenario.run(app, book, 0, scenario.memory())
    |> scenario.reopened(app, book, 0)
  io.println("memory: scenario passed, and reopened invoices were collected")
  fixed(app)
  io.println("memory: fixed schedule replayed with identical trace")
  reopening()
  let seeds =
    int.range(from: 0, to: 300, with: [], run: fn(acc, i) { [i, ..acc] })
  list.each(seeds, fn(seed) {
    let assert Ok(run) = sim.explore(fresh(app), requests(app), seed, 80)
    let assert Ok(replay) = sim.run(fresh(app), run.schedule)
    let assert True = run.trace == replay.trace as int.to_string(seed)
    let assert True = list.all(run.trace, sound) as string.inspect(run.trace)
    let _ = scenario.within_limit(book(run.store, "acme"))
    let _ = scenario.within_limit(book(replay.store, "acme"))
    Nil
  })
  // One of the same seeds breaks the limit where `reopen` forgets the total.
  let assert Ok(control) = ledger.new(forgetful())
  let assert True =
    list.any(seeds, fn(seed) {
      let assert Ok(run) =
        sim.explore(fresh(control), requests(control), seed, 80)
      let assert Some(book) = book(run.store, "acme")
      policy.open_total(book) > book.account.limit
    })
  io.println(
    "memory: "
    <> int.to_string(list.length(seeds))
    <> " explored schedules replayed and kept open total within limit; without the read one of them ended over it",
  )
}
