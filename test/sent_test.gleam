//// A message over a link is known by its sender's text, in memory: a repeat
//// after the code of the link has changed, and another text under the same ID.
//// `sent_check` has the same on PostgreSQL.

import gleam/dict
import gleam/list
import gleam/result
import gleam/string
import owing.{type Desk, type Office, type Rows, Approve}
import pair
import shire/error
import shire/link.{type Link}
import shire/port.{type Memory}
import shire/runtime.{type Store}
import shire/schedule.{
  type Action, Cut, Deliver, Failure, Faulted, Settle, Submit,
}
import shire/simulation

type World {
  World(
    desk: Desk(Memory(Rows)),
    office: Office(Memory(Rows)),
    asking: Store(Memory(Rows)),
    cases: Store(Memory(Rows)),
  )
}

fn empty() -> World {
  let desk = owing.desk(owing.told_memory())
  let office = owing.office(owing.case_memory(), owing.rule)
  World(
    desk,
    office,
    runtime.memory(desk.definition, dict.new()),
    runtime.memory(office.definition, dict.new()),
  )
}

/// Run this over stores that have a past, with the desk's request and the link
/// of a release.
fn run(
  world: World,
  link: fn(Desk(Memory(Rows)), Office(Memory(Rows))) -> Link,
  request: #(String, Int),
  schedule: List(Action),
) {
  let World(desk:, office:, ..) = world
  let assert Ok(sim) =
    simulation.new(
      world:,
      contexts: [
        simulation.context(world.asking, fn(w, s) { World(..w, asking: s) }),
        simulation.context(world.cases, fn(w, s) { World(..w, cases: s) }),
      ],
      links: [link(desk, office)],
      calls: [
        simulation.call("ask", desk.ask, request),
        simulation.call("approve", office.cases, Approve("a")),
      ],
      always: fn(_) { Ok(Nil) },
      idle: fn(_) { Ok(Nil) },
      settled: fn(_) { Ok(Nil) },
    )
  simulation.run(sim, schedule)
}

/// Stop after every commit of an owed request, and go on with other code.
pub fn a_repeat_after_a_change_of_the_link_test() {
  let request = #("a", 100)
  let told = fn(before, after) {
    let assert Ok(first) = run(empty(), owing.questions, request, before)
    let assert Ok(second) = run(first.world, owing.reworded, request, after)
    assert dict.to_list(runtime.data(second.world.cases))
      == [#("a", ["approved"])]
    dict.to_list(runtime.data(second.world.asking))
  }
  // The request was taken, and nobody recorded that.
  let taken = [Submit("ask"), Cut("ask.0", 1)]
  assert told(taken, [Deliver("ask.0"), Submit("approve"), Settle])
    == [#("a", ["later approved"])]
  // The answer was taken too, from the queue.
  let answered = list.append(taken, [Submit("approve"), Cut("approve.1", 1)])
  assert told(answered, [Settle]) == [#("a", ["approved"])]
  // Or with the request, which had come again.
  let answered = list.append(taken, [Submit("approve"), Cut("ask.0", 2)])
  assert told(answered, [Settle]) == [#("a", ["approved"])]
}

pub fn a_message_without_an_answer_test() {
  let asker = pair.asker()
  let helper = pair.helper()
  let run = fn(world: #(_, _), command, schedule) {
    let assert Ok(sim) =
      simulation.new(
        world:,
        contexts: [
          simulation.context(world.0, fn(w: #(_, _), s) { #(s, w.1) }),
          simulation.context(world.1, fn(w: #(_, _), s) { #(w.0, s) }),
        ],
        links: [
          pair.questions(asker, helper),
          link.forward(from: asker.news, to: helper.answer, command:),
        ],
        calls: [simulation.call("tell", asker.tell, "yes")],
        always: fn(_) { Ok(Nil) },
        idle: fn(_) { Ok(Nil) },
        settled: fn(_) { Ok(Nil) },
      )
    let assert Ok(run) = simulation.run(sim, schedule)
    run
  }
  let empty = #(
    runtime.memory(asker.definition, Nil),
    runtime.memory(helper.definition, Nil),
  )
  let before = run(empty, fn(text) { text }, [Submit("tell"), Cut("tell.0", 1)])
  let after = run(before.world, fn(text) { "no " <> text }, [Settle])
  let assert [frame] = list.filter(after.trace, fn(f) { f.commits != [] })
  assert list.map(frame.commits, fn(c) { #(c.context, c.command, c.again) })
    == [#("helper", "\"yes\"", True), #("asker", "\"yes\"", False)]
}

/// The desk has lost its request, and gives the message ID to another one. The
/// link gives the same command for both, so only the desk's text tells them
/// apart.
pub fn another_request_under_the_same_id_test() {
  let first = [Submit("ask"), Deliver("ask.0")]
  let assert Ok(first) = run(empty(), owing.vague, #("a", 100), first)
  let lost =
    World(
      ..first.world,
      asking: runtime.memory(first.world.desk.definition, dict.new()),
    )
  let faulted = fn(request, schedule) {
    let assert Error(Failure(problem: Faulted(fault), ..)) =
      run(lost, owing.vague, request, schedule)
    fault
  }
  let deliver = [Submit("ask"), Deliver("ask.0")]
  assert faulted(#("a", 200), deliver) == error.ReusedId
  // Nor does it take the answer to the first one.
  let answer = [Submit("ask"), Submit("approve"), Deliver("approve.1")]
  assert faulted(#("a", 200), answer) == error.Internal(not_asked)
  // The same request again is the control.
  let again = list.append(deliver, [Submit("approve"), Settle])
  let assert Ok(run) = run(lost, owing.vague, #("a", 100), again)
  assert dict.to_list(runtime.data(run.world.asking)) == [#("a", ["approved"])]
}

const not_asked =
  "the request here with this ID is not the one that this reply answers"

/// An outlet goes where its first link went, in a later simulation too.
pub fn another_address_test() {
  let assert Ok(used) = run(empty(), owing.questions, #("a", 100), [])
  let World(desk:, office:, ..) = used.world
  let simulated = fn(linked) {
    simulation.new(
      world: Nil,
      contexts: [
        simulation.context(used.world.asking, fn(w, _) { w }),
        simulation.context(used.world.cases, fn(w, _) { w }),
      ],
      links: [linked],
      calls: [],
      always: fn(_) { Ok(Nil) },
      idle: fn(_) { Ok(Nil) },
      settled: fn(_) { Ok(Nil) },
    )
    |> result.replace(Nil)
  }
  assert simulated(owing.reworded(desk, office)) == Ok(Nil)
  let assert Error(error.Invalid(text)) =
    simulated(
      link.forward(from: desk.questions, to: office.cases, command: fn(q) {
        Approve(q.0)
      }),
    )
  assert string.contains(text, "a forward to office.cases")
}
