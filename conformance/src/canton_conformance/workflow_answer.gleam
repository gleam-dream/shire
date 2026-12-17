//// A workflow answers when its run rests: a command after which the run
//// rests is answered in its turn, one after which it waits is owed until
//// the run next rests, and a refusal is answered at once. A trip asks an
//// errand and is answered by the errand's rest: done in time, lapsed on
//// its own deadline, or, once lapsed, never again by a late finish.

import canton.{Applied, Owed, Refused}
import canton/contract
import canton/memory
import canton/system.{type Context, type System}
import canton/workflow.{type Run}
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import canton_conformance/support/errand.{
  type Errand, type ErrandCommand, type ErrandRefusal, type ErrandTimer,
  type Trip, type TripCommand, type TripRefusal, type TripTimer, Away, Back,
  Begin, Done, DoneLate, Finish, Go, Lapsed, Working,
}
import canton_conformance/support/listing
import canton_conformance/support/origin.{type Origin}
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp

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
  ]
}

type World {
  World(
    system: System(Origin),
    clock: memory.Clock,
    errand: Context(
      Run(Errand, ErrandTimer),
      ErrandCommand,
      ErrandTimer,
      Errand,
      ErrandRefusal,
      Origin,
    ),
    trip: Context(
      Run(Trip, TripTimer),
      TripCommand,
      TripTimer,
      Trip,
      TripRefusal,
      Origin,
    ),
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
  let assert Ok(errand_ctx) = system.get(started, errand_handle)
  let assert Ok(trip_ctx) = system.get(started, trip_handle)
  World(started, clock, errand_ctx, trip_ctx)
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
  read.state.state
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
  assert read.state.state == DoneLate
  clean(world)
}

fn an_errand_waiting_owes_its_asker(rig: Rig) {
  let world = world(rig)
  assert go(world, 10) == Owed
  assert listing.settle(world.system) == 1
  let assert Ok(read) = system.read(world.errand, contract.partition("e"))
  assert read.state.state == Working
  // Both owe: the errand the trip's ask, the trip its direct caller.
  let assert Ok(owed) = system.owed(world.system)
  assert list.map(owed, fn(one) { #(one.context, one.asked == None) })
    |> list.sort(fn(a, b) {
      string.compare(contract.name_text(a.0), contract.name_text(b.0))
    })
    == [#(contract.name("errand"), False), #(contract.name("trip"), True)]
}
