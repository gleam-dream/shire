//// An answer owed to an asking state machine: the asked state machine accepts
//// the ask and owes its answer; the later turn that settles it writes the
//// answer line, naming the ask, at the ask's root and one deeper than the ask,
//// and the asker hears it once, as if it had come at once.

import gleam/dynamic
import gleam/list
import gleam/option.{Some}
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied}
import shire/backend.{Answer, Line}
import shire/contract
import shire/memory
import shire/system.{type StateMachine, type System}
import shire/work.{Deliver, LineId}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/clerk
import shire_conformance/support/codecs
import shire_conformance/support/desk.{Decide, Every, Yes}
import shire_conformance/support/ids
import shire_conformance/support/listing
import shire_conformance/support/origin.{type Origin}

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(an_ask_owed_is_answered_by_the_turn_that_settles_it),
    scenario.of(the_answer_a_later_turn_writes_carries_the_asks_root),
    scenario.of(an_answer_to_an_ask_still_owed_is_a_violation),
  ]
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

type World {
  World(
    rig: Rig,
    system: System(Origin),
    backend: backend.Backend,
    desk: StateMachine(
      desk.State,
      desk.Command,
      desk.Timer,
      desk.Verdict,
      Nil,
      Origin,
    ),
    clerk: StateMachine(
      clerk.State,
      clerk.Command,
      shire.NoTimer,
      Nil,
      Nil,
      Origin,
    ),
  )
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: t0())
  let #(plan, desk_handle) =
    system.plan(origins: origin.codec())
    |> system.add(desk.definition(rig.storage(rig, fn(_) { desk.initial() })))
  let #(plan, clerk_handle) =
    system.add(
      plan,
      clerk.definition(rig.storage(rig, fn(_) { clerk.initial() })),
    )
  let store = rig.backend(rig, clock)
  let assert Ok(started) = system.start(plan, on: store)
  let assert Ok(desk_state_machine) = system.get(started, desk_handle)
  let assert Ok(clerk_state_machine) = system.get(started, clerk_handle)
  World(rig, started, store, desk_state_machine, clerk_state_machine)
}

fn ask_line() -> work.LineId {
  LineId(clerk.name(), contract.partition("c"), 1)
}

/// Its lines, each with its depth.
fn desk_lines(world: World) -> List(#(backend.Line, Int)) {
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      state_machine: desk.name(),
      partition: contract.partition("d"),
    )
  list.map(snapshot.lines, fn(one) { #(one.0, { one.1 }.depth) })
}

fn heard(world: World) -> List(#(String, contract.Reply(desk.Verdict, Nil))) {
  let assert Ok(read) = system.read(world.clerk, contract.partition("c"))
  read.state.heard
}

fn violations(world: World) -> List(system.Violation) {
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(1), [])
  report.violations
}

fn an_ask_owed_is_answered_by_the_turn_that_settles_it(rig: Rig) {
  let world = world(rig)
  assert system.send(
      world.clerk,
      contract.id("file"),
      origin.a_test(),
      clerk.File("c", "d", "t1"),
    )
    == Applied(Nil)
  let ask = Deliver(desk.name(), ask_line())
  assert listing.perform(world.system, ask) == system.Settled
  // Owed: no answer line yet, nothing for the clerk to hear, and the
  // reconciliation finds nothing wrong with an ask owed.
  assert desk_lines(world) == []
  assert listing.settle(world.system) == 0
  assert heard(world) == []
  let assert Ok([owed]) = system.owed(world.system)
  assert owed.asked == Some(ask_line())
  assert violations(world) == []
  // The decision settles it: the answer line names the ask, its cause is
  // the ask's delivery, and it is one deeper than the ask.
  assert system.send(
      world.desk,
      contract.id("decide"),
      origin.a_test(),
      Decide("d", "t1", True, Every),
    )
    == Applied(Yes)
  assert desk_lines(world)
    == [
      #(
        Line(
          cause: ids.of(ask, into: "d"),
          message: Answer(
            ask: ask_line(),
            came: contract.Answered(codecs.term().encode(Yes)),
          ),
        ),
        2,
      ),
    ]
  assert listing.settle(world.system) == 1
  assert heard(world) == [#("t1", contract.Answered(Yes))]
  let assert Ok([]) = system.owed(world.system)
  assert violations(world) == []
}

fn the_answer_a_later_turn_writes_carries_the_asks_root(rig: Rig) {
  let world = world(rig)
  assert system.send(
      world.clerk,
      contract.id("file"),
      origin.a_test(),
      clerk.File("c", "d", "t1"),
    )
    == Applied(Nil)
  assert listing.settle(world.system) == 1
  assert system.send(
      world.desk,
      contract.id("decide"),
      origin.a_test(),
      Decide("d", "t1", True, Every),
    )
    == Applied(Yes)
  // The answer line belongs to the clerk's chain, not the decision's.
  let assert Ok(rooted) =
    system.root(
      world.system,
      of: system.OfLine(LineId(desk.name(), contract.partition("d"), 1)),
    )
  assert rooted.root.id == contract.id("file")
  assert rooted.root.of == clerk.name()
}

fn an_answer_to_an_ask_still_owed_is_a_violation(rig: Rig) {
  let world = world(rig)
  assert system.send(
      world.clerk,
      contract.id("file"),
      origin.a_test(),
      clerk.File("c", "d", "t1"),
    )
    == Applied(Nil)
  assert listing.perform(world.system, Deliver(desk.name(), ask_line()))
    == system.Settled
  // A turn that answers the ask, as its delivery would, without settling
  // what is owed.
  let assert Ok(_) =
    world.backend.turn(
      desk.name(),
      contract.partition("d"),
      backend.Entry(contract.id("forged"), backend.Unguarded),
      fn(_) {
        #(
          backend.Commit(
            record: backend.Decided(
              contract.id("forged"),
              "",
              backend.WasApplied(""),
              backend.Direct("a forger|it forges"),
              t0(),
            ),
            lines: [
              Line(
                cause: ids.of(Deliver(desk.name(), ask_line()), into: "d"),
                message: Answer(
                  ask: ask_line(),
                  came: contract.Answered(codecs.term().encode(Yes)),
                ),
              ),
            ],
            timers: [],
            owes: option.None,
            settled: [],
          ),
          dynamic.nil(),
        )
      },
    )
  assert violations(world)
    == [
      system.AnsweredWhileOwed(ask_line(), [
        LineId(desk.name(), contract.partition("d"), 1),
      ]),
    ]
}
