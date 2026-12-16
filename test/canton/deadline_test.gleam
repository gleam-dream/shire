//// A workflow's deadlines as instants, on each backend: a shipment must
//// ship within eight hours of its order, and is reminded after one. A
//// note changes its state and never moves a deadline; the reminder fires
//// once and is spent; shipping after the eight hours is refused by the
//// time of the turn, whether or not the deadline has fired; a shipment
//// that expired rests, and an order placed again makes it wait again.

import canton.{Applied, Refused}
import canton/backend.{type Backend}
import canton/contract.{type Codec, Codec, DecodeError}
import canton/memory
import canton/system.{type Context, type System, Parked, Settled}
import canton/work.{Fire, TimerId}
import canton/workflow.{
  type Next, type Run, Deadline, Rest, Resting, Run, Stay, Wait, Waiting,
  Workflow,
}
import gleam/dynamic
import gleam/list
import gleam/option
import gleam/order
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import support/listing
import support/origin.{type Origin}
import support/reads
import support/rig.{type Rig}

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

pub type Signal {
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

fn signals() -> Codec(Signal) {
  Codec(
    encode: fn(signal) {
      case signal {
        Remind -> "remind"
        Expire -> "expire"
      }
    },
    decode: fn(text) {
      case text {
        "remind" -> Ok(Remind)
        "expire" -> Ok(Expire)
        _ -> Error(DecodeError("not a signal: " <> text))
      }
    },
  )
}

fn waiting(state: State) -> Next(State, Signal) {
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

pub fn flow() -> workflow.Workflow(State, Command, Signal, Refusal) {
  Workflow(
    initial: New,
    decide: fn(state, at, command) {
      case state, command {
        New, Order(_, stubborn) | Expired, Order(_, stubborn) ->
          Ok(
            waiting(Ordered(
              due: timestamp.add(at, duration.hours(8)),
              notes: 0,
              stubborn:,
            )),
          )
        Ordered(due:, notes:, stubborn:), Note(_) ->
          Ok(waiting(Ordered(due:, notes: notes + 1, stubborn:)))
        Ordered(due:, ..), Ship(_) ->
          case timestamp.compare(at, due) {
            order.Gt -> Error(TooLate(due))
            _ -> Ok(Rest(Shipped(at), []))
          }
        _, _ -> Error(NotOrdered)
      }
    },
    react: fn(state, _at, signal) {
      case state, signal {
        // The reminder is spent: declaring the same deadlines again arms
        // nothing.
        Ordered(..), Remind -> Ok(waiting(state))
        Ordered(stubborn: True, ..), Expire -> Ok(Stay([]))
        Ordered(..), Expire -> Ok(Rest(Expired, []))
        // A deadline of a shipment never ordered: a person must look.
        New, _ -> Error("a deadline of a shipment never ordered")
        _, _ -> Ok(Stay([]))
      }
    },
  )
}

type World {
  World(
    rig: Rig,
    backend: Backend,
    system: System(Origin),
    clock: memory.Clock,
    shipments: Context(
      Run(State, Signal),
      Command,
      Signal,
      Nil,
      Refusal,
      Origin,
    ),
  )
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: t0())
  let inbox =
    contract.inbox(
      of: contract.name("shipments"),
      commands: rig.term(),
      key: fn(command: Command) { contract.partition(command.shipment) },
    )
    |> contract.refusing(with: rig.term())
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      canton.context(
        decider: workflow.decider(flow()),
        storage: rig.storage(rig, workflow.initial_run(flow())),
        accepts: inbox,
        signals: signals(),
        answer: canton.no_answer,
        hears: [],
      ),
    )
  let backend = rig.backend(rig, clock)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(shipments) = system.get(started, handle)
  World(rig, backend, started, clock, shipments)
}

fn send(world: World, id: String, command: Command) {
  system.send(world.shipments, contract.id(id), origin.a_test(), command)
}

fn run(world: World) -> Run(State, Signal) {
  let assert Ok(run) = reads.state(world.shipments, contract.partition("s1"))
  run
}

fn armed(world: World) -> List(#(Signal, Timestamp)) {
  let assert Ok(armed) = reads.armed(world.shipments, contract.partition("s1"))
  list.map(armed, fn(one) { #(one.signal, one.due) })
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

pub fn a_change_of_state_never_moves_a_deadline_test() {
  use rig <- rig.each()
  let world = world(rig)
  assert send(world, "o", Order("s1", False)) == canton.Owed
  assert armed(world) == [#(Remind, hours(1)), #(Expire, hours(8))]
  // A note half an hour later changes the state and declares the same
  // deadlines: they stand where they were.
  memory.set(world.clock, to: timestamp.add(t0(), duration.minutes(30)))
  assert send(world, "n", Note("s1")) == canton.Owed
  assert run(world).state == Ordered(due: hours(8), notes: 1, stubborn: False)
  assert armed(world) == [#(Remind, hours(1)), #(Expire, hours(8))]
  // Not armed again either: each timer is the one the order armed.
  assert generations(world) == [#("expire", 1), #("remind", 1)]
}

pub fn a_run_waits_on_several_deadlines_and_each_fires_once_test() {
  use rig <- rig.each()
  let world = world(rig)
  assert send(world, "o", Order("s1", False)) == canton.Owed
  let assert Waiting(until:) = run(world).standing
  assert workflow.deadlines(until)
    == [Deadline(hours(1), Remind), Deadline(hours(8), Expire)]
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
  assert run(world) == Run(Expired, Resting)
  assert armed(world) == []
}

pub fn a_late_command_is_refused_by_its_time_before_the_deadline_fires_test() {
  use rig <- rig.each()
  let world = world(rig)
  assert send(world, "o", Order("s1", False)) == canton.Owed
  // Nine hours later, with the expiry not yet fired: the time refuses it.
  at(world, 9)
  assert send(world, "late", Ship("s1")) == Refused(TooLate(hours(8)))
}

pub fn a_command_on_time_is_taken_and_the_run_rests_unarmed_test() {
  use rig <- rig.each()
  let world = world(rig)
  assert send(world, "o", Order("s1", False)) == canton.Owed
  at(world, 7)
  assert send(world, "ship", Ship("s1")) == Applied(Nil)
  assert run(world) == Run(Shipped(hours(7)), Resting)
  assert armed(world) == []
}

pub fn a_resting_run_waits_again_test() {
  use rig <- rig.each()
  let world = world(rig)
  assert send(world, "o1", Order("s1", False)) == canton.Owed
  at(world, 8)
  let _ = listing.settle(world.system)
  assert run(world) == Run(Expired, Resting)
  // Ordered again an hour later: it waits on new deadlines.
  at(world, 9)
  assert send(world, "o2", Order("s1", False)) == canton.Owed
  assert armed(world) == [#(Remind, hours(10)), #(Expire, hours(17))]
}

pub fn a_run_left_waiting_on_spent_deadlines_is_reported_test() {
  use rig <- rig.each()
  let world = world(rig)
  assert send(world, "o", Order("s1", True)) == canton.Owed
  at(world, 8)
  let _ = listing.settle(world.system)
  // Its rules kept it waiting on deadlines that all fired: nothing will
  // wake it, and the reconciliation says so.
  let assert Waiting(_) = run(world).standing
  assert armed(world) == []
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(1), [
      workflow.awake(of: world.shipments),
    ])
  let assert [
    system.Broken(invariant: "a run that waits has a deadline armed", ..),
  ] = report.violations
}

pub fn a_resend_answers_from_the_record_at_the_recorded_time_test() {
  use rig <- rig.each()
  let world = world(rig)
  assert send(world, "o", Order("s1", False)) == canton.Owed
  at(world, 7)
  assert send(world, "ship", Ship("s1")) == Applied(Nil)
  // Sent again at nine, after the deadline: the record answers, as it was
  // decided at seven, and nothing is decided again.
  at(world, 9)
  assert send(world, "ship", Ship("s1")) == Applied(Nil)
  assert run(world) == Run(Shipped(hours(7)), Resting)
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

pub fn a_signal_cannot_be_sent_test() {
  // `send` takes the context's commands, and no inbox carries a signal:
  // these annotations hold only while no signal can be sent.
  let _send: fn(
    Context(state, command, signal, answer, refusal, origin),
    contract.Id,
    origin,
    command,
  ) -> canton.Answer(answer, refusal) = system.send
  let _tell: fn(contract.Inbox(command, answer, refusal), command) ->
    canton.Effect(signal) = canton.tell
  let _ask: fn(contract.Inbox(command, answer, refusal), command) ->
    canton.Effect(signal) = canton.ask
  Nil
}

pub fn a_signal_the_run_cannot_take_is_set_aside_at_once_test() {
  use rig <- rig.each()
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
  assert run(world) == Run(New, Resting)
}
