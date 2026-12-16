//// What reaches a workflow's run after it ended, on each backend: a
//// reservation (`support/reservation`) that gave up before the holds
//// answered. A late hold it lets go is let go, a direct command it refuses
//// is answered refused, the same each time, and a late answer it refuses
//// is parked; its run stays as it ended in each.

import canton.{Refused}
import canton/contract
import canton/memory
import canton/system.{type Context, type System, Settled}
import canton/work.{type Work, Deliver, Fire}
import canton/workflow.{type Run, Ended, Run}
import gleam/list
import gleam/time/duration
import gleam/time/timestamp
import support/holds
import support/listing
import support/origin.{type Origin}
import support/reservation.{GaveUp, Over}
import support/rig.{type Rig}

type World {
  World(
    system: System(Origin),
    clock: memory.Clock,
    reservation: Context(
      Run(reservation.State, reservation.Command),
      reservation.Command,
      Nil,
      reservation.Refusal,
      Origin,
    ),
    holds: Context(
      holds.State,
      holds.Command,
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
    system.add(plan, holds.definition(rig.storage(rig, holds.initial())))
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
) -> Run(reservation.State, reservation.Command) {
  let assert Ok(run) = system.read(world.reservation, contract.partition(id))
  run
}

fn an_account(world: World, account: String) -> holds.State {
  let assert Ok(state) = system.read(world.holds, contract.partition(account))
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
    == canton.Applied(Nil)
  memory.advance(world.clock, by: duration.minutes(5))
  perform_only(world, is_fire)
  assert a_reservation(world, id) == Run(GaveUp(account), Ended)
}

pub fn a_late_hold_an_ended_run_lets_go_is_let_go_test() {
  use rig <- rig.each()
  let world = world(rig)
  given_up(world, "r1", "acc1", 4)
  // The holds place the hold and answer; the ended run tells them to let
  // it go, and they do.
  listing.settle(world.system)
  assert holds.available(an_account(world, "acc1")) == 10
  assert a_reservation(world, "r1") == Run(GaveUp("acc1"), Ended)
  assert listing.parked(world.system) == []
}

pub fn a_direct_command_an_ended_run_refuses_is_answered_refused_test() {
  use rig <- rig.each()
  let world = world(rig)
  given_up(world, "r2", "acc2", 4)
  let refused = Refused(Over(GaveUp("acc2")))
  assert send(world, "late", reservation.TooLate("r2")) == refused
  // The same id answers the same again.
  assert send(world, "late", reservation.TooLate("r2")) == refused
  assert a_reservation(world, "r2") == Run(GaveUp("acc2"), Ended)
}

pub fn a_late_answer_an_ended_run_refuses_is_parked_test() {
  use rig <- rig.each()
  let world = world(rig)
  // More than the limit: the holds refuse, and the run refuses their
  // answer.
  given_up(world, "r3", "acc3", 50)
  listing.settle(world.system)
  let assert Ok([parked]) = system.parked_in(world.reservation)
  let assert Deliver(reader, _) = parked.work
  assert reader == contract.name("reservation")
  assert parked.why == work.Refused(Over(GaveUp("acc3")))
  assert a_reservation(world, "r3") == Run(GaveUp("acc3"), Ended)
}
