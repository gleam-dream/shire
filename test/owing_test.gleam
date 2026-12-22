//// Obligations in memory: the reply to a request that was owed, under every
//// order of deliveries, losses and clocks that the seeds find.

import folio/error
import folio/runtime.{type Store, Accepted, Owed, Refused, Reproduced, Settled}
import folio/schedule.{Advance, Cut, Deliver, Settle, Submit}
import folio/simulation
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import owing.{type Rows, type Rule, Approve, Cancel, Expire, Open}

type World {
  World(cases: Rows, told: Rows)
}

fn office(rule: Rule) {
  let office = owing.office(owing.case_memory(), rule)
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
  let #(office, cases) = office(rule)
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
  assert failure.problem == schedule.Faulted(error.Invalid("settlement"))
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
      Advance("office", 100),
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
}

/// The control: a decision that settles without looking ends in a fault, and
/// the first settlement stands.
pub fn blind_test() {
  let #(app, s) = office(owing.blind)
  let assert Ok(#(s, Owed)) =
    runtime.submit(s, "open", app.cases, Open("a", 10))
  let assert Ok(#(s, _)) = runtime.submit(s, "yes", app.cases, Cancel("a"))
  assert runtime.submit(s, "late", app.cases, Expire("a"))
    == Error(error.Invalid("settlement"))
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
