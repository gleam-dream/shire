//// Obligations in memory: the reply to a request that was owed, under every
//// order of deliveries, losses and clocks that the seeds find.

import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import owing.{type Rows, type Rule, Approve, Cancel, Expire, Open}
import shire/error
import shire/internal/moment
import shire/internal/protocol as p
import shire/port.{type Memory}
import shire/runtime.{type Store, Accepted, Owed, Refused, Reproduced, Settled}
import shire/schedule.{Advance, Cut, Deliver, Settle, Submit}
import shire/simulation

type World {
  World(cases: Rows, told: Rows)
}

fn office(rule: Rule) {
  office_over(owing.case_memory(), rule)
}

fn office_over(port: owing.CasePort(Memory(Rows)), rule: Rule) {
  let office = owing.office(port, rule)
  #(office, runtime.checked(runtime.memory(office.definition, dict.new())))
}

/// Told at most once, and what became of the case.
fn agree(w: World) -> Result(Nil, String) {
  use #(id, told) <- list.try_each(dict.to_list(w.told))
  case dict.get(w.cases, id) == Ok(told) {
    True -> Ok(Nil)
    False -> Error(id <> " was told something else")
  }
}

fn simulated(rule: Rule) {
  simulated_over(owing.case_memory(), rule)
}

fn simulated_over(port: owing.CasePort(Memory(Rows)), rule: Rule) {
  simulated_with(port, rule, fn(_) { [] })
}

fn simulated_with(
  port: owing.CasePort(Memory(Rows)),
  rule: Rule,
  more: fn(owing.Office(Memory(Rows))) -> List(simulation.Call),
) {
  let #(office, cases) = office_over(port, rule)
  let desk = owing.desk(owing.told_memory())
  let told = runtime.memory(desk.definition, dict.new())
  let assert Ok(sim) =
    simulation.new(
      world: World(dict.new(), dict.new()),
      contexts: [
        simulation.context(told, fn(w, s) { World(..w, told: runtime.data(s)) }),
        simulation.context(cases, fn(w, s) {
          World(..w, cases: runtime.data(s))
        }),
      ],
      links: [owing.questions(desk, office)],
      calls: [
        simulation.call("ask", desk.ask, #("a", 100)),
        simulation.call("ask b", desk.ask, #("b", 100)),
        simulation.call("approve", office.cases, Approve("a")),
        simulation.call("cancel", office.cases, Cancel("a")),
        simulation.call("cancel b", office.cases, Cancel("b")),
        simulation.call("approve b", office.cases, Approve("b")),
        ..more(office)
      ],
      always: agree,
      idle: fn(_) { Ok(Nil) },
      settled: fn(w: World) {
        case dict.size(w.told) == dict.size(w.cases) {
          True -> Ok(Nil)
          False -> Error("somebody was not told")
        }
      },
    )
  sim
}

pub fn every_order_test() {
  let sim = simulated(owing.rule)
  let ends =
    int.range(0, 400, [], fn(ends, seed) {
      let assert Ok(run) = simulation.explore(sim, seed, 30)
      dict.values(run.world.told) |> list.flatten |> list.append(ends)
    })
  let count = fn(end) { list.count(ends, fn(e) { e == end }) }
  assert count("approved") > 20
  assert count("cancelled") > 20
  assert count("expired") > 20
}

/// The control: a decision that settles without looking ends in a fault.
pub fn blind_rule_test() {
  let sim = simulated(owing.blind)
  let assert Error(failure) =
    int.range(0, 50, Ok(Nil), fn(so_far, seed) {
      result.try(so_far, fn(_) {
        simulation.explore(sim, seed, 30) |> result.replace(Nil)
      })
    })
  assert failure.problem
    == schedule.Faulted(error.Invalid("settlement of cases"))
}

/// A simulation of stores that have a past: the request was delivered in an
/// earlier one, and its reply waits. What follows is as in one run, also when
/// the reply is cut after its commit.
pub fn resumed_test() {
  let #(office, cases) = office(owing.rule)
  let desk = owing.desk(owing.told_memory())
  let told = runtime.memory(desk.definition, dict.new())
  let start = fn(world) {
    let assert Ok(sim) =
      simulation.new(
        world:,
        contexts: [
          simulation.context(told_in(world), fn(w, s) { #(s, cases_in(w)) }),
          simulation.context(cases_in(world), fn(w, s) { #(told_in(w), s) }),
        ],
        links: [owing.questions(desk, office)],
        calls: [
          simulation.call("ask", desk.ask, #("a", 100)),
          simulation.call("approve", office.cases, Approve("a")),
        ],
        always: fn(_) { Ok(Nil) },
        idle: fn(_) { Ok(Nil) },
        settled: fn(_) { Ok(Nil) },
      )
    sim
  }
  let before = [Submit("ask"), Deliver("ask.0"), Submit("approve")]
  let assert Ok(first) = simulation.run(start(#(told, cases)), before)
  let assert Ok(whole) =
    simulation.run(start(#(told, cases)), list.append(before, [Settle]))
  // Work of an earlier run is named by its context.
  let reply = "office.0"
  let ends = fn(schedule) {
    let assert Ok(run) = simulation.run(start(first.world), schedule)
    #(runtime.data(told_in(run.world)), runtime.data(cases_in(run.world)))
  }
  let expected = #(
    runtime.data(told_in(whole.world)),
    runtime.data(cases_in(whole.world)),
  )
  assert dict.to_list(expected.0) == [#("a", ["approved"])]
  assert ends([Settle]) == expected
  assert ends([Cut(reply, 1), Settle]) == expected
  let assert Ok(cut) = simulation.run(start(first.world), [Cut(reply, 1)])
  assert list.map(cut.trace, fn(frame) { list.length(frame.commits) }) == [1]
}

fn told_in(world: #(a, b)) -> a {
  world.0
}

fn cases_in(world: #(a, b)) -> b {
  world.1
}

/// Stop after every commit of an owed request, and do it again.
pub fn every_boundary_test() {
  let sim = simulated(owing.rule)
  list.each([[], [Cut("ask.0", 1)], [Cut("ask.0", 2)]], fn(before) {
    list.each([[], [Cut("approve.1", 1)], [Cut("approve.1", 2)]], fn(after) {
      let schedule =
        list.flatten([
          [Submit("ask")],
          before,
          [Deliver("ask.0"), Submit("approve")],
          after,
          [Settle],
        ])
      let assert Ok(run) = simulation.run(sim, schedule)
      assert dict.to_list(run.world.told) == [#("a", ["approved"])]
    })
  })
  // The case is settled, and its reply delivered, before the desk's own
  // record of the request.
  let assert Ok(run) =
    simulation.run(sim, [
      Submit("ask"),
      Cut("ask.0", 1),
      Submit("approve"),
      Deliver("approve.1"),
      Deliver("ask.0"),
      Submit("cancel"),
      Advance("office", moment.timestamp(100)),
      Settle,
    ])
  assert dict.to_list(run.world.told) == [#("a", ["approved"])]
}

/// A request that is sent again after its settlement brings the answer itself.
/// The queued reply has the same ID, whichever comes first.
pub fn repeated_request_test() {
  let sim = simulated(owing.rule)
  let settled = [Submit("ask"), Cut("ask.0", 1), Submit("approve")]
  let request = Deliver("ask.0")
  let reply = Deliver("approve.1")
  list.each([[request, reply], [reply, request]], fn(order) {
    let assert Ok(run) =
      simulation.run(sim, list.flatten([settled, order, [Settle]]))
    assert dict.to_list(run.world.told) == [#("a", ["approved"])]
    let assert Ok(frame) = list.find(run.trace, fn(f) { f.action == request })
    assert list.map(frame.commits, fn(c) { #(c.context, c.again, c.outcome) })
      == [
        #("office", True, "accepted \"approved\""),
        #("desk", order == [reply, request], "accepted Nil"),
        #("desk", False, "accepted Nil"),
      ]
  })
}

/// The office owes an answer and does not know to whom: here the first request
/// came from a caller. The same one over the link says who asks.
pub fn unknown_asker_test() {
  let id = "shire:desk:" <> p.child_id("", "input:ask", 0)
  let sim =
    simulated_with(owing.case_memory(), owing.rule, fn(office) {
      [simulation.call(id, office.cases, Open("a", 100))]
    })
  let assert Ok(run) =
    simulation.run(sim, [
      Submit("ask"),
      Submit(id),
      Deliver("ask.0"),
      Submit("approve"),
      Settle,
    ])
  assert dict.to_list(run.world.told) == [#("a", ["approved"])]
}

pub fn direct_test() {
  let #(app, s) = office(owing.rule)
  let submit = fn(s, id, command) {
    let assert Ok(#(s, outcome)) = runtime.submit(s, id, app.cases, command)
    #(s, outcome)
  }
  let settlement = fn(s: Store(_), id) {
    let assert Ok(found) = runtime.settlement(s, id, app.cases)
    found
  }
  let #(s, first) = submit(s, "open", Open("a", 10))
  assert first == Owed
  assert settlement(s, "open") == Some(runtime.Open)
  assert settlement(s, "nothing") == None
  let #(s, ended) = submit(s, "no", Cancel("a"))
  assert ended == Accepted("cancelled")
  assert settlement(s, "open") == Some(Settled(Error("cancelled")))
  assert settlement(s, "no") == None
  // The receipt is what it was, and so is a second settlement.
  assert submit(s, "open", Open("a", 10)).1 == Owed
  let #(s, late) = submit(s, "late", Expire("a"))
  assert late == Refused("closed")
  assert settlement(s, "open") == Some(Settled(Error("cancelled")))
  assert runtime.replay(s, "open") == Ok(Reproduced)
  assert runtime.replay(s, "no") == Ok(Reproduced)
  // An address of another definition, though it has the same name and formats.
  let #(other, _) = office(owing.rule)
  assert runtime.settlement(s, "open", other.cases)
    == Error(error.Mismatch("cases"))
  assert runtime.settlement(s, "nothing", other.cases)
    == Error(error.Mismatch("cases"))
}

/// The control: a decision that settles without looking ends in a fault, and
/// the first settlement stands.
pub fn blind_test() {
  let #(app, s) = office(owing.blind)
  let assert Ok(#(s, Owed)) =
    runtime.submit(s, "open", app.cases, Open("a", 10))
  let assert Ok(#(s, _)) = runtime.submit(s, "yes", app.cases, Cancel("a"))
  assert runtime.submit(s, "late", app.cases, Expire("a"))
    == Error(error.Invalid("settlement of cases"))
  assert runtime.settlement(s, "open", app.cases)
    == Ok(Some(Settled(Error("cancelled"))))
}

/// One settlement ends every obligation of its instance, and only its own.
pub fn several_test() {
  let #(app, s) = office(owing.shared)
  let assert Ok(#(s, Owed)) = runtime.submit(s, "1", app.cases, Open("a", 10))
  let assert Ok(#(s, Owed)) = runtime.submit(s, "2", app.cases, Open("a", 10))
  let assert Ok(#(s, Owed)) = runtime.submit(s, "3", app.cases, Open("b", 10))
  let assert Ok(#(s, _)) = runtime.submit(s, "end", app.cases, Expire("a"))
  let ended = Ok(Some(Settled(Error("expired"))))
  assert runtime.settlement(s, "1", app.cases) == ended
  assert runtime.settlement(s, "2", app.cases) == ended
  assert runtime.settlement(s, "3", app.cases) == Ok(Some(runtime.Open))
}

/// A settlement whose save breaks a constraint that the decision names is a
/// refusal like any other: the instance owes as before, and its deadline stays.
pub fn named_constraint_test() {
  let #(app, s) = office_over(owing.limited_memory(), owing.limited)
  let assert Ok(#(s, Owed)) = runtime.submit(s, "1", app.cases, Open("a", 10))
  let assert Ok(#(s, Owed)) = runtime.submit(s, "2", app.cases, Open("b", 10))
  let assert Ok(#(s, Accepted(_))) =
    runtime.submit(s, "yes", app.cases, Approve("a"))
  let assert Ok(#(s, Refused("another"))) =
    runtime.submit(s, "no", app.cases, Approve("b"))
  assert runtime.replay(s, "no") == Ok(Reproduced)
  assert runtime.settlement(s, "2", app.cases) == Ok(Some(runtime.Open))
  assert dict.get(runtime.data(s), "b") == Ok(["open"])
  let assert Ok(s) = runtime.at(s, moment.timestamp(10))
  let assert Ok([expiry]) = runtime.ready(s, 10)
  let assert Ok(#(s, _)) = runtime.deliver(s, expiry)
  assert runtime.settlement(s, "2", app.cases)
    == Ok(Some(Settled(Error("expired"))))
}

/// Over a link, whoever asked hears of the settlement that came, and never of
/// the one that the table refused.
pub fn named_constraint_every_order_test() {
  let sim = simulated_over(owing.limited_memory(), owing.limited)
  let refused =
    int.range(0, 300, 0, fn(refused, seed) {
      let assert Ok(run) = simulation.explore(sim, seed, 30)
      let both = dict.values(run.world.cases)
      assert list.count(both, fn(status) { status == ["approved"] }) <= 1
      refused
      + list.count(run.trace, fn(frame) {
        list.any(frame.commits, fn(c) { c.outcome == "refused \"another\"" })
      })
    })
  assert refused > 10
}
