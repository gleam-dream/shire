//// A workflow answers each command when its rules say: a command answered
//// at rest after which the run rests is answered in its turn, one after
//// which it waits is owed until the run next rests, and a refusal is
//// answered at once. A trip asks an errand and is answered by the errand's
//// rest: done in time, lapsed on its own deadline, or, once lapsed, never
//// again by a late finish. A command answered now is answered in its turn
//// while the run keeps waiting, its deadline untouched; the next rest
//// settles what was owed before it, and never it. A tour asks several
//// errands in one move and is answered when the last of them answers.

import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied, Owed, Refused}
import shire/backend
import shire/contract
import shire/memory
import shire/system.{type StateMachine, type System}
import shire/work.{Fire}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/attempt.{
  type Attempt, type AttemptCommand, type AttemptRefusal, type AttemptTimer,
  Expired, Guess, Pending, SignedIn, Start, Window,
}
import shire_conformance/support/errand.{
  type Errand, type ErrandCommand, type ErrandRefusal, type ErrandTimer,
  type Tour, type TourCommand, type TourTimer, type Trip, type TripCommand,
  type TripRefusal, type TripTimer, Away, Back, Begin, Done, DoneLate, Finish,
  Gather, Go, Joined, Lapsed, Out, Working,
}
import shire_conformance/support/flows.{type Seen, Seen}
import shire_conformance/support/listing
import shire_conformance/support/origin.{type Origin}

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_command_after_which_the_run_waits_is_owed_until_it_rests),
    scenario.of(a_trip_is_answered_by_the_errand_done_in_time),
    scenario.of(a_trip_is_answered_by_the_errands_own_deadline),
    scenario.of(
      a_late_finish_after_the_errand_rested_answers_the_trip_nothing_more,
    ),
    scenario.of(an_errand_waiting_owes_its_asker),
    scenario.of(
      a_tour_asks_its_errands_in_one_move_and_rests_on_the_last_answer,
    ),
    scenario.of(a_waiting_run_answers_a_command_now_and_keeps_its_deadline),
    scenario.of(a_rest_settles_what_was_owed_and_not_what_was_answered_now),
  ]
}

type World {
  World(
    system: System(Origin),
    clock: memory.Clock,
    errand: StateMachine(
      Errand,
      ErrandCommand,
      ErrandTimer,
      Errand,
      ErrandRefusal,
      Origin,
    ),
    trip: StateMachine(Trip, TripCommand, TripTimer, Trip, TripRefusal, Origin),
  )
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let #(plan, errand_handle) =
    system.plan(origins: origin.codec())
    |> system.add(errand.errand(rig.storage(rig, errand.errand_initial())))
  let #(plan, trip_handle) =
    system.add(plan, errand.trip(rig.storage(rig, errand.trip_initial())))
  let assert Ok(started) = system.start(plan, on: rig.backend(rig, clock))
  let assert Ok(errand_state_machine) = system.get(started, errand_handle)
  let assert Ok(trip_state_machine) = system.get(started, trip_handle)
  World(started, clock, errand_state_machine, trip_state_machine)
}

fn to_errand(world: World, id: String, command: ErrandCommand) {
  system.send(world.errand, contract.id(id), origin.a_test(), command)
}

fn go(world: World, minutes: Int) {
  system.send(
    world.trip,
    contract.id("go"),
    origin.a_test(),
    Go("t", "e", minutes),
  )
}

fn trip_state(world: World) -> Trip {
  let assert Ok(read) = system.read(world.trip, contract.partition("t"))
  read.state
}

fn clean(world: World) -> Nil {
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(1), [])
  assert report.violations == []
  assert report.owed == []
}

fn a_command_after_which_the_run_waits_is_owed_until_it_rests(rig: Rig) {
  let world = world(rig)
  assert to_errand(world, "b", Begin("e", 10)) == Owed
  assert to_errand(world, "b", Begin("e", 10)) == Owed
  let assert Ok([_]) = system.owed(world.system)
  // A refusal is answered at once, while the run waits.
  assert to_errand(world, "b2", Begin("e", 10)) == Refused(errand.AlreadyBegun)
  // The finish rests the run: answered in its turn, and the begin with it.
  assert to_errand(world, "f", Finish("e")) == Applied(Done)
  assert to_errand(world, "b", Begin("e", 10)) == Applied(Done)
  // A command after which the run rests again is answered at once.
  assert to_errand(world, "f2", Finish("e")) == Applied(Done)
  clean(world)
}

fn a_trip_is_answered_by_the_errand_done_in_time(rig: Rig) {
  let world = world(rig)
  assert go(world, 10) == Owed
  assert listing.settle(world.system) == 1
  assert trip_state(world) == Away
  memory.advance(world.clock, by: duration.minutes(5))
  assert to_errand(world, "f", Finish("e")) == Applied(Done)
  assert listing.settle(world.system) == 1
  assert trip_state(world) == Back(Done)
  assert go(world, 10) == Applied(Back(Done))
  clean(world)
}

fn a_trip_is_answered_by_the_errands_own_deadline(rig: Rig) {
  let world = world(rig)
  assert go(world, 10) == Owed
  assert listing.settle(world.system) == 1
  memory.advance(world.clock, by: duration.minutes(11))
  // The errand's deadline fires and rests it lapsed; the trip hears that.
  let _ = listing.settle(world.system)
  assert trip_state(world) == Back(Lapsed)
  assert go(world, 10) == Applied(Back(Lapsed))
  clean(world)
}

fn a_late_finish_after_the_errand_rested_answers_the_trip_nothing_more(
  rig: Rig,
) {
  let world = world(rig)
  assert go(world, 10) == Owed
  assert listing.settle(world.system) == 1
  memory.advance(world.clock, by: duration.minutes(11))
  let _ = listing.settle(world.system)
  assert trip_state(world) == Back(Lapsed)
  // Done late: the errand corrects its record, rest to rest, and owes
  // nobody; the trip was answered once, and stays as it was.
  assert to_errand(world, "late", Finish("e")) == Applied(DoneLate)
  assert listing.settle(world.system) == 0
  assert trip_state(world) == Back(Lapsed)
  let assert Ok(read) = system.read(world.errand, contract.partition("e"))
  assert read.state == DoneLate
  clean(world)
}

fn an_errand_waiting_owes_its_asker(rig: Rig) {
  let world = world(rig)
  assert go(world, 10) == Owed
  assert listing.settle(world.system) == 1
  let assert Ok(read) = system.read(world.errand, contract.partition("e"))
  assert read.state == Working
  // Both owe: the errand the trip's ask, the trip its direct caller.
  let assert Ok(owed) = system.owed(world.system)
  assert list.map(owed, fn(one) { #(one.state_machine, one.asked == None) })
    |> list.sort(fn(a, b) {
      string.compare(contract.name_text(a.0), contract.name_text(b.0))
    })
    == [#(contract.name("errand"), False), #(contract.name("trip"), True)]
}

// Fan-out and join.

type Tours {
  Tours(
    system: System(Origin),
    clock: memory.Clock,
    errand: StateMachine(
      Errand,
      ErrandCommand,
      ErrandTimer,
      Errand,
      ErrandRefusal,
      Origin,
    ),
    tour: StateMachine(Tour, TourCommand, TourTimer, Tour, Nil, Origin),
  )
}

fn tours(rig: Rig) -> Tours {
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let #(plan, errand_handle) =
    system.plan(origins: origin.codec())
    |> system.add(errand.errand(rig.storage(rig, errand.errand_initial())))
  let #(plan, tour_handle) =
    system.add(plan, errand.tour(rig.storage(rig, errand.tour_initial())))
  let assert Ok(started) = system.start(plan, on: rig.backend(rig, clock))
  let assert Ok(errand_state_machine) = system.get(started, errand_handle)
  let assert Ok(tour_state_machine) = system.get(started, tour_handle)
  Tours(started, clock, errand_state_machine, tour_state_machine)
}

fn gather(world: Tours) {
  system.send(
    world.tour,
    contract.id("gather"),
    origin.a_test(),
    Gather("g", ["e1", "e2", "e3"], 10),
  )
}

fn finish(world: Tours, errand: String) {
  system.send(
    world.errand,
    contract.id("finish " <> errand),
    origin.a_test(),
    Finish(errand),
  )
}

fn tour_state(world: Tours) -> Tour {
  let assert Ok(read) = system.read(world.tour, contract.partition("g"))
  read.state
}

fn a_tour_asks_its_errands_in_one_move_and_rests_on_the_last_answer(rig: Rig) {
  let world = tours(rig)
  // One move asks three errands, and the tour waits.
  assert gather(world) == Owed
  assert listing.settle(world.system) == 3
  list.each(["e1", "e2", "e3"], fn(one) {
    let assert Ok(read) = system.read(world.errand, contract.partition(one))
    assert read.state == Working
  })
  // Each errand owes the tour, and the tour owes its caller.
  let assert Ok(owed) = system.owed(world.system)
  assert list.count(owed, fn(one) {
      one.state_machine == contract.name("errand")
    })
    == 3
  assert list.count(owed, fn(one) { one.state_machine == contract.name("tour") })
    == 1
  // An answer that is not the last keeps the tour waiting, still owing.
  assert finish(world, "e2") == Applied(Done)
  assert listing.settle(world.system) == 1
  assert tour_state(world) == Out(out: ["e1", "e3"], back: [#("e2", Done)])
  assert gather(world) == Owed
  assert finish(world, "e1") == Applied(Done)
  assert listing.settle(world.system) == 1
  assert tour_state(world)
    == Out(out: ["e3"], back: [#("e2", Done), #("e1", Done)])
  assert gather(world) == Owed
  // The last answer, here an errand's own deadline, is the join: the tour
  // rests, and answers its caller.
  memory.advance(world.clock, by: duration.minutes(11))
  let _ = listing.settle(world.system)
  let joined = Joined([#("e2", Done), #("e1", Done), #("e3", Lapsed)])
  assert tour_state(world) == joined
  assert gather(world) == Applied(joined)
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(1), [])
  assert report.violations == []
  assert report.owed == []
}

// Answered now.

type Attempts {
  Attempts(
    rig: Rig,
    backend: backend.Backend,
    system: System(Origin),
    clock: memory.Clock,
    attempt: StateMachine(
      Attempt,
      AttemptCommand,
      AttemptTimer,
      Attempt,
      AttemptRefusal,
      Origin,
    ),
  )
}

fn t0() -> timestamp.Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

fn minute(n: Int) -> timestamp.Timestamp {
  timestamp.add(t0(), duration.minutes(n))
}

fn attempts(rig: Rig) -> Attempts {
  let clock = memory.clock(at: t0())
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(attempt.attempt(rig.storage(rig, attempt.initial())))
  let backend = rig.backend(rig, clock)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(state_machine) = system.get(started, handle)
  Attempts(rig, backend, started, clock, state_machine)
}

fn to_attempt(world: Attempts, id: String, command: AttemptCommand) {
  system.send(world.attempt, contract.id(id), origin.a_test(), command)
}

fn attempt_run(world: Attempts) -> Seen(Attempt, AttemptTimer) {
  let assert Ok(run) = flows.seen(world.attempt, contract.partition("a"))
  run
}

/// The window's timer as armed, with how many times it was armed.
fn window(world: Attempts) -> List(#(AttemptTimer, timestamp.Timestamp, Int)) {
  let assert Ok(read) = system.read(world.attempt, contract.partition("a"))
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      state_machine: contract.name("attempt"),
      partition: contract.partition("a"),
    )
  list.map(read.armed, fn(one) {
    let assert [row] = snapshot.timers
    #(one.timer, one.due, row.generation)
  })
}

fn owed_ids(world: Attempts) -> List(contract.Id) {
  let assert Ok(owed) = system.owed(world.system)
  list.map(owed, fn(one) { one.id })
}

fn a_waiting_run_answers_a_command_now_and_keeps_its_deadline(rig: Rig) {
  let world = attempts(rig)
  assert to_attempt(world, "s", Start("a", 10, 3)) == Owed
  assert window(world) == [#(Window, minute(10), 1)]
  // A wrong code at minute nine: answered in its turn, from the state
  // after the move, while the attempt keeps waiting on the same window.
  memory.set(world.clock, to: minute(9))
  assert to_attempt(world, "g1", Guess("a", "0000"))
    == Applied(Pending(until: minute(10), left: 2))
  assert attempt_run(world)
    == Seen(Pending(until: minute(10), left: 2), [
      system.Armed(Window, minute(10)),
    ])
  // Not armed again: the timer is the one the start armed.
  assert window(world) == [#(Window, minute(10), 1)]
  // The start is still owed, and only the start.
  assert owed_ids(world) == [contract.id("s")]
  assert to_attempt(world, "s", Start("a", 10, 3)) == Owed
  // The same id again answers the same, and is not decided again.
  assert to_attempt(world, "g1", Guess("a", "0000"))
    == Applied(Pending(until: minute(10), left: 2))
  assert attempt_run(world).state == Pending(until: minute(10), left: 2)
  // The window closes at its instant, and not before.
  memory.set(world.clock, to: timestamp.add(minute(10), duration.seconds(-1)))
  assert listing.pending(world.system) == []
  memory.set(world.clock, to: minute(10))
  let assert [Fire(_) as fired] = listing.pending(world.system)
  assert listing.perform(world.system, fired) == system.Settled
  assert attempt_run(world) == Seen(Expired, [])
  // The rest settled the start; the code answered now answers as it did.
  assert to_attempt(world, "s", Start("a", 10, 3)) == Applied(Expired)
  assert to_attempt(world, "g1", Guess("a", "0000"))
    == Applied(Pending(until: minute(10), left: 2))
  assert owed_ids(world) == []
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(1), [
      flows.owes_only_while_waiting(world.attempt),
    ])
  assert report.violations == []
  assert report.owed == []
}

fn a_rest_settles_what_was_owed_and_not_what_was_answered_now(rig: Rig) {
  let world = attempts(rig)
  assert to_attempt(world, "s", Start("a", 10, 3)) == Owed
  memory.set(world.clock, to: minute(2))
  assert to_attempt(world, "g1", Guess("a", "0000"))
    == Applied(Pending(until: minute(10), left: 2))
  memory.set(world.clock, to: minute(4))
  assert to_attempt(world, "g2", Guess("a", "9999"))
    == Applied(Pending(until: minute(10), left: 1))
  assert owed_ids(world) == [contract.id("s")]
  // The right code rests the attempt: answered in its turn, and the start
  // owed before it with it.
  assert to_attempt(world, "r", Guess("a", attempt.code)) == Applied(SignedIn)
  assert to_attempt(world, "s", Start("a", 10, 3)) == Applied(SignedIn)
  // Each code answered now keeps its own answer: the rest settled none.
  assert to_attempt(world, "g1", Guess("a", "0000"))
    == Applied(Pending(until: minute(10), left: 2))
  assert to_attempt(world, "g2", Guess("a", "9999"))
    == Applied(Pending(until: minute(10), left: 1))
  assert window(world) == []
  assert owed_ids(world) == []
  // The window's deadline was disarmed: nothing fires at its instant.
  memory.set(world.clock, to: minute(10))
  assert listing.pending(world.system) == []
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(1), [
      flows.owes_only_while_waiting(world.attempt),
    ])
  assert report.violations == []
  assert report.owed == []
}
