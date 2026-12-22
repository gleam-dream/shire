//// Memory entry point: `gleam run -m ledger_memory`. Runs a
//// fixed schedule with a lost reply and a deadline delivered twice, and
//// replays explored schedules on fresh stores.

import folio/port.{type Memory}
import folio/runtime
import folio/schedule.{Advance, Deliver, Submit}
import folio/simulation.{type Simulation}
import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, Some}
import gleam/string
import ledger.{type Ledger, type Ports, Ports}
import ledger/memory.{type Books}
import ledger/moment
import ledger/policy.{
  type Book, Account, Cancelled, Current, Open, OverLimit, Overdue, Reminded,
  Standing,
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

/// The control: a `reopen` port that does not read the open total, over books
/// that nothing keeps.
fn forgetful() -> Ports(Memory(Books)) {
  Ports(
    ..memory.unkept(),
    reopen: memory.reopen(fn(books, c) {
      let standing = memory.standing(books, c.account)
      #(
        memory.invoice(books, c.account, c.invoice),
        Standing(..standing, open: 0),
      )
    }),
  )
}

/// The same port over books that keep the limit.
fn caught() -> Ports(Memory(Books)) {
  Ports(..memory.ports(), reopen: memory.within_limits(forgetful().reopen))
}

fn fresh(app: App) -> Store {
  let assert Ok(#(s, runtime.Accepted(300))) =
    runtime.submit(store(app), "open", app.credit, OpenAccount("acme", 300))
  s
}

/// The world is the store, so that a check can go on from where a run ended.
fn simulated(
  app: App,
  calls: List(simulation.Call),
  always: fn(Store) -> Result(Nil, String),
) -> Simulation(Store) {
  let start = fresh(app)
  let anything = fn(_) { Ok(Nil) }
  let assert Ok(sim) =
    simulation.new(
      world: start,
      contexts: [simulation.context(start, fn(_, store) { store })],
      links: [],
      calls:,
      always:,
      idle: anything,
      settled: anything,
    )
  sim
}

fn within_limit(store: Store) -> Result(Nil, String) {
  let assert Some(book) = book(store, "acme")
  case policy.open_total(book) <= book.account.limit {
    True -> Ok(Nil)
    False -> Error("acme is over its limit")
  }
}

fn explored(app: App) -> Simulation(Store) {
  let calls = [
    simulation.call("a", app.invoice, Issue("acme", "a", 100, 5)),
    simulation.call("b", app.invoice, Issue("acme", "b", 150, 8)),
    simulation.call("c", app.invoice, Issue("acme", "c", 120, 3)),
    simulation.call("pay-a", app.payment, Pay("acme", "a", "p1", 100)),
    simulation.call("pay-b", app.payment, Pay("acme", "b", "p2", 200)),
    simulation.call("cancel-c", app.invoice, Cancel("acme", "c")),
    simulation.call("limit", app.credit, SetLimit("acme", 200)),
    simulation.call("again", app.invoice, Issue("acme", "d", 90, 2)),
    simulation.call("reopen-c", app.reopen, Reopen("acme", "c")),
  ]
  simulated(app, calls, within_limit)
}

/// A hand-written schedule: the issue is submitted again because its reply was
/// lost, and the overdue step fires after grace.
fn fixed(app: App) -> Nil {
  let sim =
    simulated(
      app,
      [
        simulation.call("x", app.invoice, Issue("acme", "x", 100, 10)),
        simulation.call(
          "late",
          app.collection,
          Collect("acme", "x", MarkOverdue),
        ),
      ],
      within_limit,
    )
  let schedule = [
    Submit("x"),
    Submit("x"),
    Advance("ledger", moment.timestamp(10)),
    Deliver("x.0"),
    Advance("ledger", moment.timestamp(10 + ledger.grace)),
    Deliver("x.0.0"),
    Submit("late"),
  ]
  let assert Ok(run) = simulation.run(sim, schedule)
  let assert True = simulation.run(sim, schedule) == Ok(run)
  let told =
    list.map(run.trace, fn(frame) {
      list.map(frame.commits, fn(c) {
        #(moment.unix(c.time), c.workflow, c.outcome, c.again)
      })
    })
  let assert [
    [#(0, "invoice", "accepted IssuedWithin(200)", False)],
    [#(0, "invoice", "accepted IssuedWithin(200)", True)],
    [],
    [#(10, "collection", "accepted Reminded", False)],
    [],
    [#(1010, "collection", "accepted Overdue", False)],
    [#(1010, "collection", "refused OutOfStep", False)],
  ] = told
    as string.inspect(told)
  // What each stage saved, and what it left due.
  let stage = fn(steps) {
    let assert Ok(prefix) = simulation.run(sim, list.take(schedule, steps))
    let assert Ok(due) = runtime.ready(prefix.world, 10)
    let invoice = scenario.invoice(book(prefix.world, "acme"), "x")
    #(prefix.world, #(invoice.status, invoice.stage), due)
  }
  let assert #(issued, #(Open, Current), []) = stage(2)
  let assert #(waiting, #(Open, Current), [deadline]) = stage(3)
  let assert #(_, #(Open, Reminded), []) = stage(4)
  let assert #(_, #(Open, Reminded), [_]) = stage(5)
  let assert #(_, #(Open, Overdue), []) = stage(6)
  let assert #(_, #(Open, Overdue), []) = stage(7)
  // A second issue tried on a copy of the store is refused, and leaves no row.
  let assert Ok(#(tried, runtime.Refused(OverLimit(100, 300)))) =
    runtime.submit(issued, "y", app.invoice, Issue("acme", "y", 250, 10))
  let assert #(100, 300) = scenario.within_limit(book(tried, "acme"))
  let assert #(100, 300) = scenario.within_limit(book(run.world, "acme"))
  // A deadline delivered twice is recorded once.
  let assert Ok(#(once, reminded)) = runtime.deliver(waiting, deadline)
  let assert Ok(#(twice, again)) = runtime.deliver(once, deadline)
  let assert True =
    again == reminded && runtime.data(twice) == runtime.data(once)
  let assert Ok([]) = runtime.ready(twice, 10)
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
  // Where the books keep it, the same port is refused, with the total that it
  // did not read.
  let assert Ok(app) = ledger.new(caught())
  let assert Ok(#(s, runtime.Refused(OverLimit(0, 300)))) =
    runtime.submit(setup(app), "reopen", app.reopen, Reopen("acme", "a"))
  let assert #(200, 300) = scenario.within_limit(book(s, "acme"))
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "reopen")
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
    "memory: reopen over the limit was refused with OverLimit(200, 300); without reading the total it broke the limit (open 400 > 300), and the constraint refused it with OverLimit(0, 300)",
  )
}

pub fn main() -> Nil {
  let assert Ok(app) = ledger.new(memory.ports())
  fixed(app)
  io.println("memory: fixed schedule replayed with identical trace")
  reopening()
  let seeds =
    int.range(from: 0, to: 300, with: [], run: fn(acc, i) { [i, ..acc] })
  // The limit holds after every commit, and no port fails: a fault is a
  // failure of the run. The rules alone hold it here, without the constraint.
  let assert Ok(app) = ledger.new(memory.unkept())
  let #(sim, again) = #(explored(app), explored(app))
  list.each(seeds, fn(seed) {
    case simulation.explore(sim, seed, 80) {
      Error(failure) -> panic as schedule.show(failure)
      Ok(run) -> {
        let assert Ok(replay) = simulation.run(again, run.schedule)
        let assert True = run.trace == replay.trace as int.to_string(seed)
        Nil
      }
    }
  })
  // The same seeds break the limit where `reopen` forgets the total.
  let assert Ok(control) = ledger.new(forgetful())
  let broken =
    list.count(seeds, fn(seed) {
      case simulation.explore(explored(control), seed, 80) {
        Error(schedule.Failure(schedule.Broken("acme is over its limit"), ..)) ->
          True
        Error(failure) -> panic as schedule.show(failure)
        Ok(_) -> False
      }
    })
  let assert True = broken > 0
  // None of them does where the books keep it.
  let assert Ok(app) = ledger.new(caught())
  let refused =
    list.count(seeds, fn(seed) {
      case simulation.explore(explored(app), seed, 80) {
        Error(failure) -> panic as schedule.show(failure)
        Ok(run) -> {
          use frame <- list.any(run.trace)
          use commit <- list.any(frame.commits)
          string.starts_with(commit.outcome, "refused OverLimit(0, ")
        }
      }
    })
  let assert True = refused > 0
  io.println(
    "memory: "
    <> int.to_string(list.length(seeds))
    <> " explored schedules replayed and kept the open total within the limit; without the read "
    <> int.to_string(broken)
    <> " of them broke it, and with the constraint none did, which refused a reopen in "
    <> int.to_string(refused),
  )
}
