//// What reaches a workflow's run once it rests, on each backend: a
//// reservation (`support/reservation`) that gave up before the holds
//// answered. A late hold corrects it, a late refusal changes nothing and
//// parks nothing, and a resting run reserved again waits again.

import canton.{Refused}
import canton/contract
import canton/memory
import canton/system.{type Context, type System, Settled}
import canton/work.{type Work, Fire}
import canton/workflow.{type Run, Resting, Run}
import conformance/support/holds
import conformance/support/listing
import conformance/support/origin.{type Origin}
import conformance/support/reads
import conformance/support/reservation.{AlreadyReserved, GaveUp, Kept, LetGo}
import gleam/list
import gleam/time/duration
import gleam/time/timestamp
import rig.{type Rig}

type World {
  World(
    system: System(Origin),
    clock: memory.Clock,
    reservation: Context(
      Run(reservation.State, reservation.Timer),
      reservation.Command,
      reservation.Timer,
      Nil,
      reservation.Refusal,
      Origin,
    ),
    holds: Context(
      holds.State,
      holds.Command,
      holds.Timer,
      holds.Answer,
      holds.Refusal,
      Origin,
    ),
  )
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let backend = rig.backend(rig, clock)
  let #(plan, reservation_handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      reservation.definition(rig.storage(rig, reservation.initial())),
    )
  let #(plan, holds_handle) =
    system.add(
      plan,
      holds.definition(rig.storage(rig, fn(_) { holds.initial() })),
    )
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(reservation) = system.get(started, reservation_handle)
  let assert Ok(holds) = system.get(started, holds_handle)
  World(started, clock, reservation, holds)
}

fn send(
  world: World,
  id: String,
  command: reservation.Command,
) -> canton.Answer(Nil, reservation.Refusal) {
  system.send(world.reservation, contract.id(id), origin.a_test(), command)
}

fn a_reservation(
  world: World,
  id: String,
) -> Run(reservation.State, reservation.Timer) {
  let assert Ok(run) = reads.state(world.reservation, contract.partition(id))
  run
}

fn an_account(world: World, account: String) -> holds.State {
  let assert Ok(state) = reads.state(world.holds, contract.partition(account))
  state
}

fn is_fire(work: Work) -> Bool {
  case work {
    Fire(_) -> True
    _ -> False
  }
}

/// Perform the pending work `which` keeps, until none is left.
fn perform_only(world: World, which: fn(Work) -> Bool) -> Nil {
  case list.find(listing.pending(world.system), which) {
    Error(Nil) -> Nil
    Ok(work) -> {
      assert listing.perform(world.system, work) == Settled
      perform_only(world, which)
    }
  }
}

/// A reservation of `amount` on `account`, whose deadline fires before the
/// holds hear its ask: it gave up, and the holds' answer is still to come.
fn given_up(world: World, id: String, account: String, amount: Int) -> Nil {
  assert system.send(
      world.holds,
      contract.id("limit-" <> account),
      origin.a_test(),
      holds.SetLimit(account, 10),
    )
    == canton.Applied(holds.Done)
  assert send(world, "reserve-" <> id, reservation.Reserve(id, account, amount))
    == canton.Owed
  memory.advance(world.clock, by: duration.minutes(5))
  perform_only(world, is_fire)
  assert a_reservation(world, id) == Run(GaveUp(account), Resting)
}

pub fn a_late_hold_corrects_a_resting_run_test() {
  use rig <- rig.each()
  let world = world(rig)
  given_up(world, "r1", "acc1", 4)
  // The holds place the hold and answer; the resting run hears it, rests
  // let go, and tells them to let it go, which they do.
  listing.settle(world.system)
  assert holds.available(an_account(world, "acc1")) == 10
  assert a_reservation(world, "r1") == Run(LetGo("acc1"), Resting)
  assert listing.parked(world.system) == []
}

pub fn a_late_refusal_changes_a_resting_run_in_nothing_test() {
  use rig <- rig.each()
  let world = world(rig)
  // More than the limit: the holds refuse; the run hears it and stays.
  given_up(world, "r2", "acc2", 50)
  listing.settle(world.system)
  assert a_reservation(world, "r2") == Run(GaveUp("acc2"), Resting)
  assert listing.parked(world.system) == []
}

pub fn a_resting_run_waits_again_test() {
  use rig <- rig.each()
  let world = world(rig)
  given_up(world, "r3", "acc3", 50)
  listing.settle(world.system)
  // Reserved again, within the limit: it waits again, and is kept.
  assert send(world, "again", reservation.Reserve("r3", "acc3", 4))
    == canton.Owed
  let assert Run(reservation.Asking("acc3"), workflow.Waiting(_)) =
    a_reservation(world, "r3")
  listing.settle(world.system)
  assert a_reservation(world, "r3") == Run(Kept("acc3"), Resting)
  // Kept, it refuses another reservation, the same each time.
  let refused = Refused(AlreadyReserved(Kept("acc3")))
  assert send(world, "more", reservation.Reserve("r3", "acc3", 1)) == refused
  assert send(world, "more", reservation.Reserve("r3", "acc3", 1)) == refused
}
