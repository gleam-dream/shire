//// A workflow answers each command when its rules say: a command answered
//// at rest after which the run rests is answered in its turn, one after
//// which it waits is owed until the run next rests, and a refusal is
//// answered at once. A trip asks an errand and is answered by the errand's
//// rest: done in time, lapsed on its own deadline, or, once lapsed, never
//// again by a late finish. A command answered now is answered in its turn
//// while the run keeps waiting, its deadline untouched; the next rest
//// settles what was owed before it, and never it. A tour asks several
//// errands in one move and is answered when the last of them answers, or
//// when it gives up on its own deadline, once: its errands still answer
//// it, and it hears each late answer by its rule, which ignores, records
//// or waits again without answering twice, or sets the answer aside for a
//// person. A give-up and a last answer due together end consistent
//// either way round.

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
import shire/work.{Deliver, Fire}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/attempt.{
  type Attempt, type AttemptCommand, type AttemptRefusal, type AttemptTimer,
  Expired, Guess, Pending, SignedIn, Start, Window,
}
import shire_conformance/support/errand.{
  type AfterGivingUp, type Errand, type ErrandCommand, type ErrandRefusal,
  type ErrandTimer, type Tour, type TourCommand, type TourTimer, type Trip,
  type TripCommand, type TripRefusal, type TripTimer, Abandoned, Away, Back,
  Begin, Done, DoneLate, Finish, Gather, Go, Ignores, Joined, Lapsed, Out,
  Records, Refuses, Resumes, Working,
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
    scenario.of(a_tour_that_gives_up_rests_with_what_came_back_and_answers_once),
    scenario.of(the_errands_of_a_tour_that_gave_up_still_answer_and_rest),
    scenario.of(a_tour_that_gave_up_records_a_late_answer_and_answers_no_more),
    scenario.of(a_late_answer_wakes_a_tour_that_gave_up_and_answers_no_more),
    scenario.of(a_late_answer_a_tour_that_gave_up_refuses_is_set_aside),
    scenario.of(the_last_answer_before_the_give_up_joins_the_tour),
    scenario.of(the_give_up_before_the_last_answer_abandons_the_tour),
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
    rig: Rig,
    backend: backend.Backend,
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

fn tours(rig: Rig, late: AfterGivingUp) -> Tours {
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let #(plan, errand_handle) =
    system.plan(origins: origin.codec())
    |> system.add(errand.errand(rig.storage(rig, errand.errand_initial())))
  let #(plan, tour_handle) =
    system.add(
      plan,
      errand.tour(rig.storage(rig, errand.tour_initial()), late:),
    )
  let backend = rig.backend(rig, clock)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(errand_state_machine) = system.get(started, errand_handle)
  let assert Ok(tour_state_machine) = system.get(started, tour_handle)
  Tours(rig, backend, started, clock, errand_state_machine, tour_state_machine)
}

fn gather(world: Tours) {
  gather_on(world, ["e1", "e2", "e3"], 10)
}

/// The tour's one command, by the same id each time: the first starts the
/// tour, and each again reads how it was answered.
fn gather_on(world: Tours, errands: List(String), minutes: Int) {
  system.send(
    world.tour,
    contract.id("gather"),
    origin.a_test(),
    Gather("g", errands, minutes),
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
  let world = tours(rig, Ignores)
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

// Giving up.

/// Errands given two days, longer than the tour waits.
const two_days = 2880

/// A tour of three errands given two days, `e1` back done, and the tour's
/// own day past: it gave up on `e2` and `e3`, and answered its caller.
fn given_up(rig: Rig, late: AfterGivingUp) -> Tours {
  let world = tours(rig, late)
  assert gather_on(world, ["e1", "e2", "e3"], two_days) == Owed
  assert listing.settle(world.system) == 3
  assert finish(world, "e1") == Applied(Done)
  assert listing.settle(world.system) == 1
  assert gather_on(world, ["e1", "e2", "e3"], two_days) == Owed
  memory.advance(world.clock, by: duration.hours(24))
  assert listing.settle(world.system) == 1
  assert tour_seen(world) == Seen(gave_up(), [])
  world
}

/// The tour's command of `given_up` again, by its id.
fn gather_again(world: Tours) {
  gather_on(world, ["e1", "e2", "e3"], two_days)
}

fn gave_up() -> Tour {
  Abandoned(out: ["e2", "e3"], back: [#("e1", Done)])
}

fn tour_seen(world: Tours) -> Seen(Tour, TourTimer) {
  let assert Ok(run) = flows.seen(world.tour, contract.partition("g"))
  run
}

/// Who owes, by state machine and partition, and whether a run asked.
fn owing(world: Tours) -> List(#(String, String, Bool)) {
  let assert Ok(owed) = system.owed(world.system)
  list.map(owed, fn(one) {
    #(
      contract.name_text(one.state_machine),
      contract.partition_text(one.partition),
      one.asked != None,
    )
  })
  |> list.sort(fn(a, b) { string.compare(a.1, b.1) })
}

/// Every timer row of the errand `one`, none of them armed.
fn errand_timers_spent(world: Tours, one: String) -> Bool {
  let assert Ok(read) = system.read(world.errand, contract.partition(one))
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      state_machine: contract.name("errand"),
      partition: contract.partition(one),
    )
  read.armed == []
  && snapshot.timers != []
  && list.all(snapshot.timers, fn(row) { row.status != backend.Armed })
}

fn tours_clean(world: Tours) -> system.Report {
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(1), [
      flows.owes_only_while_waiting(world.tour),
      flows.owes_only_while_waiting(world.errand),
    ])
  assert report.violations == []
  assert report.owed == []
  report
}

fn a_tour_that_gives_up_rests_with_what_came_back_and_answers_once(rig: Rig) {
  let world = given_up(rig, Ignores)
  // The give-up rested the tour with what it had, and answered its caller
  // then; the same id again reads that answer, and the tour owes nobody.
  assert gather_again(world) == Applied(gave_up())
  assert owing(world) == [#("errand", "e2", True), #("errand", "e3", True)]
  // An answer the tour ignores leaves its record and its caller's answer.
  assert finish(world, "e2") == Applied(Done)
  assert listing.settle(world.system) == 1
  assert tour_seen(world) == Seen(gave_up(), [])
  assert gather_again(world) == Applied(gave_up())
  // Nothing fell through; only the errand still working owes.
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(1), [
      flows.owes_only_while_waiting(world.tour),
      flows.owes_only_while_waiting(world.errand),
    ])
  assert report.violations == []
  assert report.parked == []
  assert list.map(report.owed, fn(one) { one.partition })
    == [contract.partition("e3")]
}

fn the_errands_of_a_tour_that_gave_up_still_answer_and_rest(rig: Rig) {
  let world = given_up(rig, Ignores)
  // Still working, each still owes the tour its answer.
  list.each(["e2", "e3"], fn(one) {
    let assert Ok(read) = system.read(world.errand, contract.partition(one))
    assert read.state == Working
  })
  assert owing(world) == [#("errand", "e2", True), #("errand", "e3", True)]
  // One rests by its command, the other by its own deadline: each answers
  // the tour, which hears it, and nothing is owed after.
  assert finish(world, "e2") == Applied(Done)
  assert listing.settle(world.system) == 1
  assert owing(world) == [#("errand", "e3", True)]
  memory.advance(world.clock, by: duration.hours(24))
  assert listing.settle(world.system) == 2
  let assert Ok(read) = system.read(world.errand, contract.partition("e3"))
  assert read.state == Lapsed
  assert owing(world) == []
  assert list.all(["e1", "e2", "e3"], errand_timers_spent(world, _))
  let report = tours_clean(world)
  assert report.parked == []
}

fn a_tour_that_gave_up_records_a_late_answer_and_answers_no_more(rig: Rig) {
  let world = given_up(rig, Records)
  assert finish(world, "e2") == Applied(Done)
  assert listing.settle(world.system) == 1
  // The tour corrects its record and stays at rest; its caller was
  // answered at the give-up, and is not answered again.
  let recorded = Abandoned(out: ["e3"], back: [#("e1", Done), #("e2", Done)])
  assert tour_seen(world) == Seen(recorded, [])
  assert gather_again(world) == Applied(gave_up())
  memory.advance(world.clock, by: duration.hours(24))
  assert listing.settle(world.system) == 2
  assert tour_seen(world)
    == Seen(
      Abandoned(out: [], back: [#("e1", Done), #("e2", Done), #("e3", Lapsed)]),
      [],
    )
  assert gather_again(world) == Applied(gave_up())
  // A new command reads the record as it stands now.
  assert system.send(
      world.tour,
      contract.id("again"),
      origin.a_test(),
      Gather("g", [], two_days),
    )
    == Applied(tour_seen(world).state)
  let report = tours_clean(world)
  assert report.parked == []
}

fn a_late_answer_wakes_a_tour_that_gave_up_and_answers_no_more(rig: Rig) {
  let world = given_up(rig, Resumes)
  // A late answer, an hour after the give-up, takes the tour back to a wait
  // of a new day for the errand still out; it owes nobody for it.
  memory.advance(world.clock, by: duration.hours(1))
  assert finish(world, "e2") == Applied(Done)
  assert listing.settle(world.system) == 1
  let woken = Out(out: ["e3"], back: [#("e1", Done), #("e2", Done)])
  assert tour_seen(world)
    == Seen(woken, [
      system.Armed(
        errand.Abandon,
        timestamp.add(
          timestamp.from_unix_seconds(1_000_000),
          duration.hours(49),
        ),
      ),
    ])
  assert owing(world) == [#("errand", "e3", True)]
  assert gather_again(world) == Applied(gave_up())
  // The last errand lapses: the tour rests joined, and its caller keeps
  // the one answer the give-up gave.
  memory.advance(world.clock, by: duration.hours(23))
  assert listing.settle(world.system) == 2
  let joined = Joined([#("e1", Done), #("e2", Done), #("e3", Lapsed)])
  assert tour_seen(world) == Seen(joined, [])
  assert gather_again(world) == Applied(gave_up())
  assert owing(world) == []
  let report = tours_clean(world)
  assert report.parked == []
}

fn a_late_answer_a_tour_that_gave_up_refuses_is_set_aside(rig: Rig) {
  let world = given_up(rig, Refuses)
  assert finish(world, "e2") == Applied(Done)
  // The tour cannot take the answer: it is parked at the tour, for a
  // person, and moves nothing.
  let assert [Deliver(..) as late] = listing.pending(world.system)
  assert listing.perform(world.system, late)
    == system.Parked(work.SetAside("the tour gave up before e2 came back"))
  assert tour_seen(world) == Seen(gave_up(), [])
  assert gather_again(world) == Applied(gave_up())
  // Reconciliation finds nothing fallen through: the answer is listed
  // apart, parked, and only the errand still working owes.
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(1), [])
  assert report.violations == []
  assert list.map(report.parked, fn(one) { one.work }) == [late]
  assert list.map(report.owed, fn(one) { one.partition })
    == [contract.partition("e3")]
  // The other errand lapses on its own deadline; its answer, late too, is
  // parked apart, and nobody is owed any more.
  memory.advance(world.clock, by: duration.hours(24))
  let assert [Fire(..) as lapse] = listing.pending(world.system)
  assert listing.perform(world.system, lapse) == system.Settled
  let assert [Deliver(..) as later] = listing.pending(world.system)
  assert listing.perform(world.system, later)
    == system.Parked(work.SetAside("the tour gave up before e3 came back"))
  let report = tours_clean(world)
  assert list.map(report.parked, fn(one) { one.work }) == [late, later]
  // A person passes both over: nothing is left parked, and nothing owed.
  list.each([late, later], fn(one) {
    let assert Ok(Nil) =
      system.skip(world.system, one, by: "ana", because: "the tour gave up")
  })
  assert listing.pending(world.system) == []
  let report = tours_clean(world)
  assert report.parked == []
  assert list.map(report.skipped, fn(one) { one.work }) == [late, later]
  assert tour_seen(world) == Seen(gave_up(), [])
  assert list.all(["e1", "e2", "e3"], errand_timers_spent(world, _))
}

/// A tour of two errands given two days, `e1` back done; at the tour's own
/// deadline, `e2` is finished: the give-up and the last answer are both
/// pending.
fn racing(rig: Rig) -> #(Tours, work.Work, work.Work) {
  let world = tours(rig, Ignores)
  assert gather_on(world, ["e1", "e2"], two_days) == Owed
  assert listing.settle(world.system) == 2
  assert finish(world, "e1") == Applied(Done)
  assert listing.settle(world.system) == 1
  memory.advance(world.clock, by: duration.hours(24))
  assert finish(world, "e2") == Applied(Done)
  let pending = listing.pending(world.system)
  let assert [Deliver(..) as answer] =
    list.filter(pending, fn(one) {
      case one {
        Deliver(..) -> True
        _ -> False
      }
    })
  let assert [Fire(..) as deadline] =
    list.filter(pending, fn(one) {
      case one {
        Fire(..) -> True
        _ -> False
      }
    })
  assert list.length(pending) == 2
  assert gather_on(world, ["e1", "e2"], two_days) == Owed
  #(world, answer, deadline)
}

fn the_last_answer_before_the_give_up_joins_the_tour(rig: Rig) {
  let #(world, answer, deadline) = racing(rig)
  assert listing.perform(world.system, answer) == system.Settled
  let joined = Joined([#("e1", Done), #("e2", Done)])
  assert tour_seen(world) == Seen(joined, [])
  // The join disarmed the deadline: it never fires.
  assert listing.perform(world.system, deadline) == system.Stale
  assert listing.pending(world.system) == []
  assert tour_seen(world) == Seen(joined, [])
  assert gather_on(world, ["e1", "e2"], two_days) == Applied(joined)
  let report = tours_clean(world)
  assert report.parked == []
}

fn the_give_up_before_the_last_answer_abandons_the_tour(rig: Rig) {
  let #(world, answer, deadline) = racing(rig)
  assert listing.perform(world.system, deadline) == system.Settled
  let abandoned = Abandoned(out: ["e2"], back: [#("e1", Done)])
  assert tour_seen(world) == Seen(abandoned, [])
  // The answer comes after the give-up: the tour hears it, and its rule
  // keeps the record and the caller's one answer as they were.
  assert listing.perform(world.system, answer) == system.Settled
  assert listing.pending(world.system) == []
  assert tour_seen(world) == Seen(abandoned, [])
  assert gather_on(world, ["e1", "e2"], two_days) == Applied(abandoned)
  let report = tours_clean(world)
  assert report.parked == []
}
