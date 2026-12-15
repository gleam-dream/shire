//// Outside calls: offered as work, performed outside any turn with the
//// call's own id, and their result delivered as a command of the partition
//// that called.

import canton.{Applied, Crashed, NotWritten}
import canton/backend.{type Backend, Backend, TurnCrashed}
import canton/contract.{type Id, Uncertain}
import canton/memory
import canton/system.{
  type Context, type System, NoPerformer, Parked, PerformedTwice, Retrying,
  Settled, Stale,
}
import canton/work.{type Work, Call, LineId}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option
import gleam/time/duration
import gleam/time/timestamp
import support/listing
import support/notices
import support/origin.{type Origin}
import support/rig.{type Rig}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

/// The mailer's performer: it tells `calls` every call it is given, then
/// crashes on "crash", is unsure on "unsure", and otherwise answers a
/// receipt.
fn mailer(
  calls: Subject(#(Id, String)),
) -> fn(Id, String) -> Result(String, contract.Uncertain) {
  fn(id, text) {
    process.send(calls, #(id, text))
    case text {
      "crash" -> panic as "the mailer crashed"
      "unsure" -> Error(Uncertain("no reply"))
      _ -> Ok("receipt:" <> text)
    }
  }
}

/// What the performer was given, in order, since the last time.
fn called(calls: Subject(#(Id, String))) -> List(#(Id, String)) {
  case process.receive(calls, 0) {
    Ok(one) -> [one, ..called(calls)]
    Error(Nil) -> []
  }
}

type World {
  World(
    rig: Rig,
    plan: system.Plan(Origin),
    handle: system.Handle(notices.State, notices.Command, Nil, notices.Refusal),
    system: System(Origin),
    backend: Backend,
    clock: memory.Clock,
    notices: Context(
      notices.State,
      notices.Command,
      Nil,
      notices.Refusal,
      Origin,
    ),
    calls: Subject(#(Id, String)),
  )
}

fn on(
  rig: Rig,
  plan: system.Plan(Origin),
  handle,
  backend: Backend,
  clock: memory.Clock,
  calls,
) -> World {
  let options =
    system.Options(
      max_attempts: 2,
      pause: duration.seconds(1),
      longest_pause: duration.seconds(8),
      claim: duration.seconds(30),
      on_commit: option.None,
    )
  let assert Ok(started) = system.start_with(plan, on: backend, options:)
  let assert Ok(notices) = system.get(started, handle)
  World(rig, plan, handle, started, backend, clock, notices, calls)
}

fn world(rig: Rig) -> World {
  let calls = process.new_subject()
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(notices.definition(rig.storage(rig, notices.initial())))
  let plan = system.performs(plan, notices.mailer(), with: mailer(calls))
  let clock = memory.clock(at: t0())
  on(rig, plan, handle, rig.backend(rig, clock), clock, calls)
}

fn with(world: World, change: fn(Backend) -> Backend) -> World {
  on(
    world.rig,
    world.plan,
    world.handle,
    change(world.backend),
    world.clock,
    world.calls,
  )
}

fn send(world: World, notice: String, text: String) -> Nil {
  assert system.send(
      world.notices,
      contract.id("send-" <> notice),
      origin.a_test(),
      notices.Send(notice, text),
    )
    == Applied(Nil)
  Nil
}

/// The call the notice `notice` wrote.
fn call(notice: String) -> Work {
  Call(LineId(contract.name("notices"), contract.partition(notice), 1))
}

fn notice(world: World, notice: String) -> notices.State {
  let assert Ok(state) = system.read(world.notices, contract.partition(notice))
  state
}

fn recorded(world: World, notice: String) -> Int {
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      context: contract.name("notices"),
      partition: contract.partition(notice),
    )
  list.length(snapshot.recorded)
}

pub fn a_call_is_performed_and_its_result_delivered_test() {
  use rig <- rig.each()
  let world = world(rig)
  send(world, "n1", "hello")
  assert listing.pending(world.system) == [call("n1")]
  assert listing.perform(world.system, call("n1")) == Settled
  assert notice(world, "n1") == notices.Sent("receipt:hello")
  // Performed once, with the call's own id.
  assert called(world.calls) == [#(system.id_of(call("n1")), "hello")]
  assert listing.pending(world.system) == []
  assert listing.perform(world.system, call("n1")) == Stale
  assert called(world.calls) == []
}

pub fn an_uncertain_result_reaches_the_rules_test() {
  use rig <- rig.each()
  let world = world(rig)
  send(world, "n2", "unsure")
  assert listing.perform(world.system, call("n2")) == Settled
  assert notice(world, "n2") == notices.Unsure("no reply")
  // An uncertain result is a result: the library does not call again.
  assert list.length(called(world.calls)) == 1
  assert listing.pending(world.system) == []
}

pub fn a_performer_that_crashes_is_tried_again_and_parks_test() {
  use rig <- rig.each()
  let world = world(rig)
  send(world, "n3", "crash")
  let assert Retrying(work.NotWritten(Crashed(_)), at:) =
    listing.perform(world.system, call("n3"))
  memory.set(world.clock, to: at)
  let assert Parked(work.NotWritten(Crashed(_))) =
    listing.perform(world.system, call("n3"))
  // Each attempt gave the performer the same id: the call's own.
  let id = system.id_of(call("n3"))
  assert called(world.calls) == [#(id, "crash"), #(id, "crash")]
  assert notice(world, "n3") == notices.Sending("crash")
  let assert [system.ParkedWork(work: parked, tries: 2, ..)] =
    listing.parked(world.system)
  assert parked == call("n3")
  // Skipped by a person, the call is passed over: the notice's next call
  // is not held behind it, and it is never performed.
  assert system.skip(world.system, call("n3"), by: "ana", because: "a test")
    == Ok(Nil)
  assert listing.pending(world.system) == []
  assert called(world.calls) == []
  assert system.send(
      world.notices,
      contract.id("again-n3"),
      origin.a_test(),
      notices.Send("n3", "hello"),
    )
    == Applied(Nil)
  let again =
    Call(LineId(contract.name("notices"), contract.partition("n3"), 2))
  assert listing.pending(world.system) == [again]
  assert listing.perform(world.system, again) == Settled
  assert notice(world, "n3") == notices.Sent("receipt:hello")
}

pub fn a_call_performed_twice_applies_its_result_once_test() {
  use rig <- rig.each()
  let world = world(rig)
  send(world, "n4", "hello")
  // The result's turn does not commit: the call is performed again, at
  // least once more, always with the same id.
  let crashing =
    with(world, fn(backend) {
      Backend(..backend, turn: fn(name, partition, entry, work) {
        case name == contract.name("notices") {
          True -> Error(TurnCrashed("the notices crashed"))
          False -> backend.turn(name, partition, entry, work)
        }
      })
    })
  let assert Retrying(work.NotWritten(Crashed(_)), at:) =
    listing.perform(crashing.system, call("n4"))
  memory.set(world.clock, to: at)
  // The result's turn commits, and its reply is lost.
  let lost =
    with(world, fn(backend) {
      Backend(..backend, turn: fn(name, partition, entry, work) {
        case backend.turn(name, partition, entry, work) {
          Ok(_) ->
            Error(backend.OutcomeUnknown(canton.CommitUnanswered("lost")))
          Error(failure) -> Error(failure)
        }
      })
    })
  let assert Retrying(work.Unknown(_), _) =
    listing.perform(lost.system, call("n4"))
  let id = system.id_of(call("n4"))
  assert called(world.calls) == [#(id, "hello"), #(id, "hello")]
  // Its result committed with its place moved: the call is not performed
  // again.
  assert listing.perform(world.system, call("n4")) == Stale
  assert called(world.calls) == []
  assert notice(world, "n4") == notices.Sent("receipt:hello")
  assert recorded(world, "n4") == 2
}

pub fn a_result_heard_with_nobody_to_perform_it_is_a_start_problem_test() {
  use rig <- rig.each()
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(notices.definition(rig.storage(rig, notices.initial())))
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let assert Error(problems) = system.start(plan, on: backend)
  assert problems
    == [NoPerformer(context: contract.name("notices"), outside: "mailer")]
}

pub fn an_outside_performed_twice_is_a_start_problem_test() {
  use rig <- rig.each()
  let calls = process.new_subject()
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(notices.definition(rig.storage(rig, notices.initial())))
  let plan =
    plan
    |> system.performs(notices.mailer(), with: mailer(calls))
    |> system.performs(notices.mailer(), with: mailer(calls))
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let assert Error(problems) = system.start(plan, on: backend)
  assert problems == [PerformedTwice(outside: "mailer")]
}

pub fn calling_an_outside_without_hearing_its_result_writes_nothing_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(notices.deaf(rig.storage(rig, notices.initial())))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(deaf) = system.get(started, handle)
  let assert NotWritten(Crashed(_)) =
    system.send(
      deaf,
      contract.id("c1"),
      origin.a_test(),
      notices.Send("n1", "hello"),
    )
  assert rig.snapshot(
      rig,
      of: backend,
      context: contract.name("notices"),
      partition: contract.partition("n1"),
    )
    == Ok(memory.Snapshot([], [], []))
}
