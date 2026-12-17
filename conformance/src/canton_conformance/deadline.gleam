//// A workflow's deadlines as instants, on each backend: a shipment must
//// ship within eight hours of its order, and is reminded after one. A
//// note keeps the run as it stands in a new state, and never moves a
//// deadline; the reminder fires once and is spent, and a note after it
//// leaves it spent while the expiry still fires at its instant; shipping
//// after the eight hours is refused by the time of the turn, whether or
//// not the deadline has fired; a shipment that expired rests, and an
//// order placed again makes it wait again. A stubborn shipment keeps its
//// state when its last deadline fires: with nothing armed it rests, and
//// answers the order it owed.

import canton.{Applied, Refused}
import canton/backend.{type Backend}
import canton/contract.{type Codec, Codec, DecodeError}
import canton/memory
import canton/system.{type Context, type System, Parked, Settled}
import canton/work.{Fire, TimerId}
import canton/workflow.{
  type Answering, type Next, AnswerAtRest, Keep, Rest, Wait,
}
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import canton_conformance/support/codecs
import canton_conformance/support/listing
import canton_conformance/support/origin.{type Origin}
import canton_conformance/support/reads
import gleam/dynamic
import gleam/list
import gleam/option
import gleam/order
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_change_of_state_never_moves_a_deadline),
    scenario.of(a_note_after_the_reminder_fired_leaves_it_spent),
    scenario.of(a_run_waits_on_several_deadlines_and_each_fires_once),
    scenario.of(a_late_command_is_refused_by_its_time_before_the_deadline_fires),
    scenario.of(a_command_on_time_is_taken_and_the_run_rests_unarmed),
    scenario.of(a_resting_run_waits_again),
    scenario.of(a_run_whose_last_deadline_fired_and_kept_rests_and_answers),
    scenario.of(a_resend_answers_from_the_record_at_the_recorded_time),
    scenario.of(a_signal_the_run_cannot_take_is_set_aside_at_once),
  ]
}

pub type State {
  New
  /// Ordered: due to ship by `due`, with `notes` notes taken.
  Ordered(due: Timestamp, notes: Int, stubborn: Bool)
  Shipped(at: Timestamp)
  Expired
}

pub type Command {
  Order(shipment: String, stubborn: Bool)
  Note(shipment: String)
  Ship(shipment: String)
}

pub type Timer {
  Remind
  Expire
}

pub type Refusal {
  TooLate(due: Timestamp)
  NotOrdered
}

fn t0() -> Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

fn hours(n: Int) -> Timestamp {
  timestamp.add(t0(), duration.hours(n))
}

fn timers() -> Codec(Timer) {
  Codec(
    encode: fn(timer) {
      case timer {
        Remind -> "remind"
        Expire -> "expire"
      }
    },
    decode: fn(text) {
      case text {
        "remind" -> Ok(Remind)
        "expire" -> Ok(Expire)
        _ -> Error(DecodeError("not a timer: " <> text))
      }
    },
  )
}

fn waiting(state: State) -> Next(State, Timer) {
  let assert Ordered(due:, ..) = state
  Wait(
    state,
    until: workflow.deadline(at: due, fires: Expire)
      |> workflow.also(
        at: timestamp.add(due, duration.hours(-7)),
        fires: Remind,
      ),
    effects: [],
  )
}

fn decide(
  state: State,
  at: Timestamp,
  command: Command,
) -> Result(Answering(State, Timer), Refusal) {
  case state, command {
    New, Order(_, stubborn) | Expired, Order(_, stubborn) ->
      Ok(
        AnswerAtRest(
          waiting(Ordered(
            due: timestamp.add(at, duration.hours(8)),
            notes: 0,
            stubborn:,
          )),
        ),
      )
    Ordered(due:, notes:, stubborn:), Note(_) ->
      Ok(AnswerAtRest(Keep(Ordered(due:, notes: notes + 1, stubborn:), [])))
    Ordered(due:, ..), Ship(_) ->
      case timestamp.compare(at, due) {
        order.Gt -> Error(TooLate(due))
        _ -> Ok(AnswerAtRest(Rest(Shipped(at), [])))
      }
    _, _ -> Error(NotOrdered)
  }
}

fn fire(
  state: State,
  _at: Timestamp,
  timer: Timer,
) -> Result(Next(State, Timer), String) {
  case state, timer {
    // The reminder is spent: declaring the same deadlines again arms
    // nothing.
    Ordered(..), Remind -> Ok(waiting(state))
    Ordered(stubborn: True, ..), Expire -> Ok(Keep(state, []))
    Ordered(..), Expire -> Ok(Rest(Expired, []))
    // A deadline of a shipment never ordered: a person must look.
    New, _ -> Error("a deadline of a shipment never ordered")
    _, _ -> Ok(Keep(state, []))
  }
}

type World {
  World(
    rig: Rig,
    backend: Backend,
    system: System(Origin),
    clock: memory.Clock,
    shipments: Context(State, Command, Timer, Nil, Refusal, Origin),
  )
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: t0())
  let inbox =
    contract.inbox(
      of: contract.name("shipments"),
      commands: codecs.term(),
      key: fn(command: Command) { contract.partition(command.shipment) },
    )
    |> contract.refusing(with: codecs.term())
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      canton.context(
        named: contract.name("shipments"),
        storage: rig.storage(rig, fn(_) { New }),
        evolve: workflow.evolve,
      )
      |> canton.accepts(inbox, decide: workflow.deciding(decide))
      |> canton.timers(codec: timers(), fire: workflow.reacting(fire)),
    )
  let backend = rig.backend(rig, clock)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(shipments) = system.get(started, handle)
  World(rig, backend, started, clock, shipments)
}

fn send(world: World, id: String, command: Command) {
  system.send(world.shipments, contract.id(id), origin.a_test(), command)
}

fn run(world: World) -> State {
  let assert Ok(state) = reads.state(world.shipments, contract.partition("s1"))
  state
}

fn armed(world: World) -> List(#(Timer, Timestamp)) {
  let assert Ok(armed) = reads.armed(world.shipments, contract.partition("s1"))
  list.map(armed, fn(one) { #(one.timer, one.due) })
  |> list.sort(fn(a, b) { timestamp.compare(a.1, b.1) })
}

/// Each timer's row as the backend keeps it: its signal's text and how
/// many times it was armed.
fn generations(world: World) -> List(#(String, Int)) {
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      context: contract.name("shipments"),
      partition: contract.partition("s1"),
    )
  list.map(snapshot.timers, fn(timer) { #(timer.signal, timer.generation) })
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

fn at(world: World, hour: Int) -> Nil {
  memory.set(world.clock, to: hours(hour))
}

fn a_change_of_state_never_moves_a_deadline(rig: Rig) {
  let world = world(rig)
  assert send(world, "o", Order("s1", False)) == canton.Owed
  assert armed(world) == [#(Remind, hours(1)), #(Expire, hours(8))]
  // A note half an hour later keeps the run as it stands, in a new state:
  // its deadlines stand where they were.
  memory.set(world.clock, to: timestamp.add(t0(), duration.minutes(30)))
  assert send(world, "n", Note("s1")) == canton.Owed
  assert run(world) == Ordered(due: hours(8), notes: 1, stubborn: False)
  assert armed(world) == [#(Remind, hours(1)), #(Expire, hours(8))]
  // Not armed again either: each timer is the one the order armed.
  assert generations(world) == [#("expire", 1), #("remind", 1)]
}

fn a_note_after_the_reminder_fired_leaves_it_spent(rig: Rig) {
  let world = world(rig)
  assert send(world, "o", Order("s1", False)) == canton.Owed
  at(world, 1)
  let assert [Fire(reminder)] = listing.pending(world.system)
  assert listing.perform(world.system, Fire(reminder)) == Settled
  assert armed(world) == [#(Expire, hours(8))]
  // A note at two keeps the run waiting on both deadlines, in a new state:
  // the spent reminder is not armed again, the expiry not armed anew, and
  // the note is owed until the run rests.
  at(world, 2)
  assert send(world, "n", Note("s1")) == canton.Owed
  assert run(world) == Ordered(due: hours(8), notes: 1, stubborn: False)
  assert armed(world) == [#(Expire, hours(8))]
  assert generations(world) == [#("expire", 1), #("remind", 1)]
  // The expiry fires at its instant, and not before; the rest answers the
  // note owed.
  memory.set(world.clock, to: timestamp.add(hours(8), duration.seconds(-1)))
  assert listing.pending(world.system) == []
  at(world, 8)
  let assert [Fire(expiry)] = listing.pending(world.system)
  assert listing.perform(world.system, Fire(expiry)) == Settled
  assert run(world) == Expired
  assert armed(world) == []
  assert send(world, "n", Note("s1")) == Applied(Nil)
}

fn a_run_waits_on_several_deadlines_and_each_fires_once(rig: Rig) {
  let world = world(rig)
  assert send(world, "o", Order("s1", False)) == canton.Owed
  assert armed(world) == [#(Remind, hours(1)), #(Expire, hours(8))]
  at(world, 1)
  let assert [Fire(reminder)] = listing.pending(world.system)
  assert listing.perform(world.system, Fire(reminder)) == Settled
  // The reminder fired and is spent: declared again unchanged it is not
  // armed again, and nothing is due.
  assert armed(world) == [#(Expire, hours(8))]
  assert listing.pending(world.system) == []
  at(world, 8)
  let assert [Fire(expiry)] = listing.pending(world.system)
  assert listing.perform(world.system, Fire(expiry)) == Settled
  assert run(world) == Expired
  assert armed(world) == []
}

fn a_late_command_is_refused_by_its_time_before_the_deadline_fires(rig: Rig) {
  let world = world(rig)
  assert send(world, "o", Order("s1", False)) == canton.Owed
  // Nine hours later, with the expiry not yet fired: the time refuses it.
  at(world, 9)
  assert send(world, "late", Ship("s1")) == Refused(TooLate(hours(8)))
}

fn a_command_on_time_is_taken_and_the_run_rests_unarmed(rig: Rig) {
  let world = world(rig)
  assert send(world, "o", Order("s1", False)) == canton.Owed
  at(world, 7)
  assert send(world, "ship", Ship("s1")) == Applied(Nil)
  assert run(world) == Shipped(hours(7))
  assert armed(world) == []
}

fn a_resting_run_waits_again(rig: Rig) {
  let world = world(rig)
  assert send(world, "o1", Order("s1", False)) == canton.Owed
  at(world, 8)
  let _ = listing.settle(world.system)
  assert run(world) == Expired
  assert armed(world) == []
  // Ordered again an hour later: it waits on new deadlines.
  at(world, 9)
  assert send(world, "o2", Order("s1", False)) == canton.Owed
  assert armed(world) == [#(Remind, hours(10)), #(Expire, hours(17))]
}

fn a_run_whose_last_deadline_fired_and_kept_rests_and_answers(rig: Rig) {
  let world = world(rig)
  assert send(world, "o", Order("s1", True)) == canton.Owed
  at(world, 1)
  let assert [Fire(reminder)] = listing.pending(world.system)
  assert listing.perform(world.system, Fire(reminder)) == Settled
  // One deadline still armed: the order is still owed.
  assert send(world, "o", Order("s1", True)) == canton.Owed
  at(world, 8)
  let assert [Fire(expiry)] = listing.pending(world.system)
  assert listing.perform(world.system, Fire(expiry)) == Settled
  // Its rules kept it as it stood when its last deadline fired: nothing
  // of it is armed, so it rests, and the order it owed is answered.
  assert run(world) == Ordered(due: hours(8), notes: 0, stubborn: True)
  assert armed(world) == []
  assert send(world, "o", Order("s1", True)) == Applied(Nil)
  let assert Ok(read) = system.read(world.shipments, contract.partition("s1"))
  assert read.owed == []
  // Nothing fires again, and nothing is left to report.
  memory.set(world.clock, to: hours(100))
  assert listing.pending(world.system) == []
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(1), [])
  assert report.violations == []
  assert report.owed == []
}

fn a_resend_answers_from_the_record_at_the_recorded_time(rig: Rig) {
  let world = world(rig)
  assert send(world, "o", Order("s1", False)) == canton.Owed
  at(world, 7)
  assert send(world, "ship", Ship("s1")) == Applied(Nil)
  // Sent again at nine, after the deadline: the record answers, as it was
  // decided at seven, and nothing is decided again.
  at(world, 9)
  assert send(world, "ship", Ship("s1")) == Applied(Nil)
  assert run(world) == Shipped(hours(7))
  // The record keeps the time it was decided at.
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      context: contract.name("shipments"),
      partition: contract.partition("s1"),
    )
  let assert Ok(record) =
    list.find(snapshot.recorded, fn(record) { record.id == contract.id("ship") })
  assert backend.recorded_at(record) == hours(7)
}

fn a_signal_the_run_cannot_take_is_set_aside_at_once(rig: Rig) {
  let world = world(rig)
  // A deadline armed for a shipment never ordered, as only a test can.
  let cause = contract.id("forged")
  let assert Ok(_) =
    world.backend.turn(
      contract.name("shipments"),
      contract.partition("s1"),
      backend.Entry(cause, backend.Unguarded),
      fn(_) {
        #(
          backend.Commit(
            record: backend.Decided(
              cause,
              "",
              backend.WasApplied(""),
              backend.Direct("a test|it arms"),
              t0(),
            ),
            lines: [],
            timers: [backend.Arm(signal: "expire", due: t0())],
            owes: option.None,
            settled: [],
          ),
          dynamic.nil(),
        )
      },
    )
  let fire =
    Fire(TimerId(
      contract.name("shipments"),
      contract.partition("s1"),
      "expire",
      1,
    ))
  // Parked at its first try, with the run's reason, and the run unchanged.
  assert listing.perform(world.system, fire)
    == Parked(work.SetAside("a deadline of a shipment never ordered"))
  assert run(world) == New
}
