//// Answers owed: a decision may apply a command and owe its answer, and a
//// later turn of the same partition, a `decide` or a `react`, settles it
//// by the command it answers. A direct caller hears `Owed` until then, and
//// the answer for good after.

import gleam/dict
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied, Crashed, NotWritten, Owed}
import shire/contract
import shire/memory
import shire/storage
import shire/system.{type StateMachine, type System, OwedAnswer}
import shire/work.{Fire}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/clerk
import shire_conformance/support/desk.{
  All, Close, Decide, Foreign, No, Nothing, Own, Quick, Request, Stray,
  Undecided, Yes,
}
import shire_conformance/support/listing
import shire_conformance/support/origin.{type Origin}

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_direct_caller_hears_owed_until_a_later_turn_settles_it),
    scenario.of(a_settle_with_nothing_owed_does_nothing),
    scenario.of(equal_commands_owed_twice_are_settled_one_at_a_time_in_order),
    scenario.of(a_command_that_owes_and_settles_itself_is_answered_at_once),
    scenario.of(settle_all_answers_everything_owed),
    scenario.of(a_reaction_settles_what_is_owed),
    scenario.of(
      a_settle_of_another_partition_or_state_machine_is_a_defect_and_writes_nothing,
    ),
    scenario.of(a_settled_answer_reads_the_state_loaded_for_the_owed_command),
    scenario.of(a_read_shows_what_a_partition_owes_and_for_how_long),
    scenario.of(an_answer_owed_has_waited_no_time_when_the_clock_went_back),
    scenario.of(a_told_command_owed_is_applied_and_owes_nobody),
  ]
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

type World {
  World(
    system: System(Origin),
    clock: memory.Clock,
    desk: StateMachine(
      desk.State,
      desk.Command,
      desk.Timer,
      desk.Verdict,
      Nil,
      Origin,
    ),
  )
}

fn world_with(
  rig: Rig,
  storage: fn(storage.Storage(desk.State, desk.Command, desk.Change)) ->
    storage.Storage(desk.State, desk.Command, desk.Change),
) -> World {
  let clock = memory.clock(at: t0())
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      desk.definition(storage(rig.storage(rig, fn(_) { desk.initial() }))),
    )
  let assert Ok(started) = system.start(plan, on: rig.backend(rig, clock))
  let assert Ok(state_machine) = system.get(started, handle)
  World(started, clock, state_machine)
}

fn world(rig: Rig) -> World {
  world_with(rig, fn(storage) { storage })
}

fn send(world: World, id: String, command: desk.Command) {
  system.send(world.desk, contract.id(id), origin.a_test(), command)
}

fn owed(world: World) -> List(#(String, contract.Id)) {
  let assert Ok(owed) = system.owed(world.system)
  list.map(owed, fn(one) { #(contract.partition_text(one.partition), one.id) })
}

fn turns(world: World) -> Int {
  let assert Ok(read) = system.read(world.desk, contract.partition("d"))
  read.turns
}

fn a_direct_caller_hears_owed_until_a_later_turn_settles_it(rig: Rig) {
  let world = world(rig)
  assert send(world, "r1", Request("d", "t1")) == Owed
  // Sent again, it is owed still: nothing is decided again.
  assert send(world, "r1", Request("d", "t1")) == Owed
  assert owed(world) == [#("d", contract.id("r1"))]
  assert send(world, "d1", Decide("d", "t1", True, Own)) == Applied(Yes)
  assert owed(world) == []
  // The answer of the turn that settled it, for good.
  assert send(world, "r1", Request("d", "t1")) == Applied(Yes)
  assert send(world, "r1", Request("d", "t1")) == Applied(Yes)
}

fn a_settle_with_nothing_owed_does_nothing(rig: Rig) {
  let world = world(rig)
  assert send(world, "d1", Decide("d", "t1", False, Own)) == Applied(No)
  assert owed(world) == []
  // Owed nothing: a request of a decided ticket is answered at once.
  assert send(world, "r1", Request("d", "t1")) == Applied(No)
}

fn equal_commands_owed_twice_are_settled_one_at_a_time_in_order(rig: Rig) {
  let world = world(rig)
  assert send(world, "r1", Request("d", "t1")) == Owed
  assert send(world, "r2", Request("d", "t1")) == Owed
  assert owed(world) == [#("d", contract.id("r1")), #("d", contract.id("r2"))]
  assert send(world, "d1", Decide("d", "t1", True, Own)) == Applied(Yes)
  // The earliest owed is settled; the other is owed still.
  assert owed(world) == [#("d", contract.id("r2"))]
  assert send(world, "r1", Request("d", "t1")) == Applied(Yes)
  assert send(world, "r2", Request("d", "t1")) == Owed
  assert send(world, "d2", Decide("d", "t1", False, Own)) == Applied(No)
  assert send(world, "r2", Request("d", "t1")) == Applied(No)
}

fn a_command_that_owes_and_settles_itself_is_answered_at_once(rig: Rig) {
  let world = world(rig)
  assert send(world, "q1", Quick("d", "t1")) == Applied(Yes)
  assert owed(world) == []
}

fn settle_all_answers_everything_owed(rig: Rig) {
  let world = world(rig)
  assert send(world, "r1", Request("d", "t1")) == Owed
  assert send(world, "r2", Request("d", "t2")) == Owed
  assert send(world, "c", Close("d")) == Applied(Undecided)
  assert owed(world) == []
  assert send(world, "r1", Request("d", "t1")) == Applied(No)
  assert send(world, "r2", Request("d", "t2")) == Applied(No)
}

fn a_reaction_settles_what_is_owed(rig: Rig) {
  let world = world(rig)
  assert send(world, "r1", Request("d", "t1")) == Owed
  memory.advance(world.clock, by: desk.patience())
  let assert [Fire(_) as lapse] = listing.pending(world.system)
  assert listing.perform(world.system, lapse) == system.Settled
  assert owed(world) == []
  assert send(world, "r1", Request("d", "t1")) == Applied(No)
}

fn a_settle_of_another_partition_or_state_machine_is_a_defect_and_writes_nothing(
  rig: Rig,
) {
  let world = world(rig)
  assert send(world, "r1", Request("d", "t1")) == Owed
  let before = turns(world)
  let assert NotWritten(Crashed(stray)) = send(world, "s1", Stray("d"))
  assert string.contains(stray, "another partition")
  let assert NotWritten(Crashed(foreign)) = send(world, "f1", Foreign("d"))
  assert string.contains(foreign, "another state machine")
  assert turns(world) == before
  assert owed(world) == [#("d", contract.id("r1"))]
}

fn a_settled_answer_reads_the_state_loaded_for_the_owed_command(rig: Rig) {
  // A storage that loads, for a decision of one ticket, only that ticket.
  let world = world_with(rig, desk.partial)
  assert send(world, "r1", Request("d", "t1")) == Owed
  assert send(world, "r2", Request("d", "t2")) == Owed
  // The second ticket is decided, and its answer left owed.
  assert send(world, "d2", Decide("d", "t2", True, Nothing)) == Applied(Yes)
  // Deciding the first settles both: the first's turn loaded only its own
  // ticket, and the second's answer is read from what is loaded for it.
  assert send(world, "d1", Decide("d", "t1", False, All)) == Applied(No)
  assert send(world, "r1", Request("d", "t1")) == Applied(No)
  assert send(world, "r2", Request("d", "t2")) == Applied(Yes)
}

fn a_read_shows_what_a_partition_owes_and_for_how_long(rig: Rig) {
  let world = world(rig)
  assert send(world, "r1", Request("d", "t1")) == Owed
  memory.advance(world.clock, by: duration.minutes(5))
  let assert Ok(read) = system.read(world.desk, contract.partition("d"))
  assert read.owed
    == [
      OwedAnswer(
        state_machine: desk.name(),
        partition: contract.partition("d"),
        id: contract.id("r1"),
        asked: None,
        since: t0(),
        age: duration.minutes(5),
      ),
    ]
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(1), [])
  assert report.violations == []
  assert report.owed == read.owed
}

fn an_answer_owed_has_waited_no_time_when_the_clock_went_back(rig: Rig) {
  let world = world(rig)
  assert send(world, "r1", Request("d", "t1")) == Owed
  // The clock the backend is given steps back past the turn that owed it.
  memory.set(world.clock, to: timestamp.add(t0(), duration.minutes(-5)))
  let assert Ok([owed]) = system.owed(world.system)
  assert owed.since == t0()
  assert owed.age == duration.seconds(0)
  let assert Ok(read) = system.read(world.desk, contract.partition("d"))
  assert read.owed == [owed]
}

fn a_told_command_owed_is_applied_and_owes_nobody(rig: Rig) {
  let clock = memory.clock(at: t0())
  let #(plan, desk_handle) =
    system.plan(origins: origin.codec())
    |> system.add(desk.definition(rig.storage(rig, fn(_) { desk.initial() })))
  let #(plan, clerk_handle) =
    system.add(
      plan,
      clerk.definition(rig.storage(rig, fn(_) { clerk.initial() })),
    )
  let assert Ok(started) = system.start(plan, on: rig.backend(rig, clock))
  let assert Ok(desk_state_machine) = system.get(started, desk_handle)
  let assert Ok(clerk_state_machine) = system.get(started, clerk_handle)
  assert system.send(
      clerk_state_machine,
      contract.id("f1"),
      origin.a_test(),
      clerk.Forward("c", "d", "t1"),
    )
    == Applied(Nil)
  assert listing.settle(started) == 1
  // Applied: the ticket is open and waits; nobody is owed its answer.
  let assert Ok(read) = system.read(desk_state_machine, contract.partition("d"))
  assert read.state == desk.State(dict.from_list([#("t1", desk.Pending(1))]))
  assert read.owed == []
  let assert Ok([]) = system.owed(started)
  // Settling it later answers nobody: no line is written.
  assert system.send(
      desk_state_machine,
      contract.id("d1"),
      origin.a_test(),
      Decide("d", "t1", True, Own),
    )
    == Applied(Yes)
  assert listing.settle(started) == 0
  let assert Ok(report) = system.reconcile(started, duration.minutes(1), [])
  assert report.violations == []
}
