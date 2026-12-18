//// Outside calls: an ask whose receiver is the world. Offered as work to
//// the state machine that called, begun (a durable mark under the call's id),
//// performed at most once outside any turn with the call's own id, their
//// result stored as the call's answer, and then delivered as an answer is,
//// as a command of the partition that called. A call with no result when
//// its patience lapses has an uncertain one; the library never performs a
//// call twice.

import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied, Crashed, NotWritten, Undecodable}
import shire/backend.{type Backend}
import shire/contract.{type Id, Failed, Uncertain}
import shire/driver
import shire/memory
import shire/simulation.{BeginCall, Fail, LoseAnswer, LoseCommit, LoseReply}
import shire/storage.{type Storage}
import shire/system.{
  type StateMachine, type System, Dropped, NoPerformer, Parked, PerformedTwice,
  Retrying, Settled, Stale, StoreFailed,
}
import shire/work.{type Work, Deliver, LineId}
import shire_conformance/flow/state
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/ids
import shire_conformance/support/listing
import shire_conformance/support/notices
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_call_is_performed_and_its_result_delivered),
    scenario.of(an_uncertain_result_reaches_the_rules),
    scenario.of(a_failed_call_reaches_the_rules_as_the_outside_s_own_failure),
    scenario.of(a_performer_that_crashes_leaves_its_call_uncertain),
    scenario.of(a_call_whose_input_cannot_be_read_parks_and_a_skip_passes_it),
    scenario.of(a_copy_that_stops_after_performing_never_performs_again),
    scenario.of(a_result_stored_with_its_reply_lost_is_delivered),
    scenario.of(a_call_slower_than_a_claim_is_performed_once),
    scenario.of(
      a_call_past_its_patience_is_uncertain_once_whoever_stores_it_first,
    ),
    scenario.of(
      a_performer_runs_in_a_process_of_its_own_that_ends_with_the_call,
    ),
    scenario.of(a_performer_that_never_returns_is_stopped_at_its_patience),
    scenario.of(
      a_performer_that_exits_or_loses_a_linked_process_leaves_its_call_uncertain,
    ),
    scenario.of(a_performer_ends_with_the_copy_that_waits_on_it),
    scenario.of(a_driver_stops_a_performer_at_its_patience_and_goes_on),
    scenario.of(
      a_driver_stopped_while_it_waits_on_a_call_stops_once_the_call_is_uncertain,
    ),
    scenario.of(
      a_driver_killed_while_it_waits_on_a_call_takes_its_performer_with_it,
    ),
    scenario.of(a_call_whose_beginning_is_not_known_is_never_performed),
    scenario.of(a_begun_call_has_a_result_once_its_patience_lapses),
    scenario.of(a_taken_call_is_completed_later),
    scenario.of(a_completion_names_a_call_begun),
    scenario.of(
      a_taken_call_past_its_patience_is_uncertain_and_a_late_completion_dropped,
    ),
    scenario.of(a_call_not_done_is_watched_as_behind),
    scenario.of(a_second_call_is_not_held_behind_a_begun_one),
    scenario.of(rules_that_call_again_on_an_uncertain_result_make_a_new_call),
    scenario.of(a_result_heard_with_nobody_to_perform_it_is_a_start_problem),
    scenario.of(an_outside_performed_twice_is_a_start_problem),
    scenario.of(calling_an_outside_without_hearing_its_result_writes_nothing),
    scenario.of(a_result_set_aside_is_retried_without_calling_again),
  ]
}

/// The uncertainty of a call whose performer outlasted its patience.
const outlasted = "what performs the call outlasted its patience and was stopped"

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

/// The mailer's performer: it tells `calls` every call it is given, runs
/// what the test left in `during` while it performs it, then crashes on
/// "crash" and on any text that starts with "again:", exits on "exit",
/// dies with a linked process that dies on "link", never returns on
/// "hang", is unsure on "unsure", fails on "bounce", and otherwise answers
/// a receipt.
fn mailer(
  calls: Subject(#(Id, String)),
  during: During,
) -> fn(Id, String) -> system.Performed(String, String) {
  fn(id, text) {
    process.send(calls, #(id, text))
    case taken(during) {
      option.Some(meanwhile) -> meanwhile()
      option.None -> Nil
    }
    case text {
      "crash" | "again:" <> _ -> panic as "the mailer crashed"
      "exit" -> {
        process.send_abnormal_exit(process.self(), "the mailer exited")
        forever()
      }
      "link" -> {
        process.spawn(fn() {
          process.send_abnormal_exit(process.self(), "a linked process died")
        })
        forever()
      }
      "hang" -> forever()
      "unsure" -> system.Finished(Error(Uncertain("no reply")))
      "bounce" -> system.Finished(Error(Failed("no such address")))
      "take:" <> _ -> system.Taken
      _ -> system.Finished(Ok("receipt:" <> text))
    }
  }
}

/// Wait until killed.
fn forever() -> a {
  process.sleep_forever()
  panic as "woken from a sleep that never ends"
}

/// What the mailer runs while it performs its next call, left where the
/// process that performs it reads it, whichever that is.
type During {
  During(key: #(String, String))
}

fn during() -> During {
  During(#("call-during", int.to_string(state.unique())))
}

/// Leave `meanwhile` for the mailer's next call to run.
fn meanwhile(during: During, meanwhile: fn() -> Nil) -> Nil {
  state.put(during.key, option.Some(meanwhile))
}

/// What the mailer runs during this call, taken: the next runs nothing.
fn taken(during: During) -> option.Option(fn() -> Nil) {
  let found = state.get(during.key, option.None)
  state.put(during.key, option.None)
  found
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
    handle: system.Handle(
      notices.State,
      notices.Command,
      shire.NoTimer,
      Nil,
      notices.Refusal,
    ),
    system: System(Origin),
    backend: Backend,
    clock: memory.Clock,
    notices: StateMachine(
      notices.State,
      notices.Command,
      shire.NoTimer,
      Nil,
      notices.Refusal,
      Origin,
    ),
    calls: Subject(#(Id, String)),
    during: During,
    storage: Storage(notices.State, notices.Command, notices.Change),
  )
}

fn on(
  rig: Rig,
  plan: system.Plan(Origin),
  handle,
  backend: Backend,
  clock: memory.Clock,
  calls,
  during,
  storage,
) -> World {
  let options =
    system.Options(
      ..system.defaults(),
      max_attempts: 2,
      pause: duration.seconds(1),
      longest_pause: duration.seconds(8),
      claim: duration.seconds(30),
    )
  let assert Ok(started) = system.start_with(plan, on: backend, options:)
  let assert Ok(notices) = system.get(started, handle)
  World(
    rig,
    plan,
    handle,
    started,
    backend,
    clock,
    notices,
    calls,
    during,
    storage,
  )
}

fn world(rig: Rig) -> World {
  let calls = process.new_subject()
  let during = during()
  let storage = rig.storage(rig, fn(_) { notices.initial() })
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(notices.definition(storage))
  let plan =
    system.performs(plan, notices.mailer(), with: mailer(calls, during))
  let clock = memory.clock(at: t0())
  on(rig, plan, handle, rig.backend(rig, clock), clock, calls, during, storage)
}

/// The world's system, started again as a later release of the notices,
/// on the same backend.
fn later(world: World) -> World {
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(notices.later(world.storage))
  let plan =
    system.performs(
      plan,
      notices.later_mailer(),
      with: mailer(world.calls, world.during),
    )
  on(
    world.rig,
    plan,
    handle,
    world.backend,
    world.clock,
    world.calls,
    world.during,
    world.storage,
  )
}

fn with(world: World, change: fn(Backend) -> Backend) -> World {
  on(
    world.rig,
    world.plan,
    world.handle,
    change(world.backend),
    world.clock,
    world.calls,
    world.during,
    world.storage,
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
  call_at(notice, 1)
}

/// The call written as the `seq`th line of the notice `notice`.
fn call_at(notice: String, seq: Int) -> Work {
  work.Call(LineId(contract.name("notices"), contract.partition(notice), seq))
}

/// The delivery of the `seq`th line of the notice `notice` to the notices.
fn line(notice: String, seq: Int) -> Work {
  Deliver(
    contract.name("notices"),
    LineId(contract.name("notices"), contract.partition(notice), seq),
  )
}

fn notice(world: World, notice: String) -> notices.State {
  let assert Ok(state) = reads.state(world.notices, contract.partition(notice))
  state
}

fn recorded(world: World, notice: String) -> Int {
  let assert Ok(snapshot) =
    rig.snapshot(
      world.rig,
      of: world.backend,
      state_machine: contract.name("notices"),
      partition: contract.partition(notice),
    )
  list.length(snapshot.recorded)
}

fn a_call_is_performed_and_its_result_delivered(rig: Rig) {
  let world = world(rig)
  send(world, "n1", "hello")
  assert listing.pending(world.system) == [call("n1")]
  assert listing.perform(world.system, call("n1")) == Settled
  // Performed once, with the call's own id, and its result stored as the
  // call's answer, the notice's next line: delivered as an answer is.
  assert called(world.calls) == [#(ids.of(call("n1"), into: "n1"), "hello")]
  assert notice(world, "n1") == notices.Sending("hello")
  assert listing.pending(world.system) == [line("n1", 2)]
  assert listing.perform(world.system, line("n1", 2)) == Settled
  assert notice(world, "n1") == notices.Sent("receipt:hello")
  assert listing.pending(world.system) == []
  assert listing.perform(world.system, call("n1")) == Stale
  assert listing.perform(world.system, line("n1", 2)) == Stale
  assert called(world.calls) == []
}

fn an_uncertain_result_reaches_the_rules(rig: Rig) {
  let world = world(rig)
  send(world, "n2", "unsure")
  assert listing.perform(world.system, call("n2")) == Settled
  assert listing.perform(world.system, line("n2", 2)) == Settled
  assert notice(world, "n2") == notices.Unsure("no reply")
  // An uncertain result is a result: the library does not call again.
  assert list.length(called(world.calls)) == 1
  assert listing.pending(world.system) == []
}

fn a_failed_call_reaches_the_rules_as_the_outside_s_own_failure(rig: Rig) {
  let world = world(rig)
  send(world, "n2", "bounce")
  assert listing.perform(world.system, call("n2")) == Settled
  assert listing.perform(world.system, line("n2", 2)) == Settled
  // Certainly not performed, for the reason the outside declares, in its
  // own type: the rules tell it from an uncertain result.
  assert notice(world, "n2") == notices.Bounced("no such address")
  assert list.length(called(world.calls)) == 1
  assert listing.pending(world.system) == []
}

/// When the mailer's patience lapses for a call begun at `at`.
fn lapsed(at: timestamp.Timestamp) -> timestamp.Timestamp {
  timestamp.add(at, notices.patience())
}

/// Another copy of the world's system, on the same backend.
fn rival(world: World) -> System(Origin) {
  system.copy_on(world.system, world.backend)
}

fn a_performer_that_crashes_leaves_its_call_uncertain(rig: Rig) {
  let world = world(rig)
  send(world, "n3", "crash")
  // The crash is the call's result: uncertain, with the reason, stored at
  // once. Nothing is tried again and nothing parks.
  assert listing.perform(world.system, call("n3")) == Settled
  assert called(world.calls) == [#(ids.of(call("n3"), into: "n3"), "crash")]
  assert listing.pending(world.system) == [line("n3", 2)]
  assert listing.perform(world.system, line("n3", 2)) == Settled
  let assert notices.Unsure(reason) = notice(world, "n3")
  assert string.contains(reason, "the mailer crashed")
  assert listing.parked(world.system) == []
  assert listing.pending(world.system) == []
  assert called(world.calls) == []
}

fn a_call_whose_input_cannot_be_read_parks_and_a_skip_passes_it(rig: Rig) {
  let world = world(rig)
  send(world, "n3", "unreadable")
  // Its input is read before the call is begun: a copy that cannot read it
  // begins nothing, and the call parks as any unreadable work does.
  let assert Retrying(work.NotWritten(Undecodable(_)), at:) =
    listing.perform(world.system, call("n3"))
  memory.set(world.clock, to: at)
  let assert Parked(work.NotWritten(Undecodable(_))) =
    listing.perform(world.system, call("n3"))
  assert called(world.calls) == []
  let assert [system.ParkedWork(work: parked, tries: 2, ..)] =
    listing.parked(world.system)
  assert parked == call("n3")
  // Skipped by a person, the call is passed over, as an ask is: its result
  // is written as passed over, with who and why, and delivered to the
  // notice; the call is never performed.
  assert system.skip(world.system, call("n3"), by: "ana", because: "a test")
    == Ok(Nil)
  // The result names the input, which a later release reads.
  let world = later(world)
  assert listing.pending(world.system) == [line("n3", 2)]
  assert listing.perform(world.system, line("n3", 2)) == Settled
  assert notice(world, "n3") == notices.Dropped("ana", "a test")
  assert listing.pending(world.system) == []
  assert called(world.calls) == []
  let assert [
    system.SkippedWork(work: skipped, by: "ana", because: "a test", ..),
  ] = listing.skipped(world.system)
  assert skipped == call("n3")
  assert system.send(
      world.notices,
      contract.id("again-n3"),
      origin.a_test(),
      notices.Send("n3", "hello"),
    )
    == Applied(Nil)
  let again = call_at("n3", 3)
  assert listing.pending(world.system) == [again]
  assert listing.perform(world.system, again) == Settled
  assert listing.perform(world.system, line("n3", 4)) == Settled
  assert notice(world, "n3") == notices.Sent("receipt:hello")
}

fn a_copy_that_stops_after_performing_never_performs_again(rig: Rig) {
  let world = world(rig)
  send(world, "n4", "hello")
  let #(backend, hand) = simulation.faulty(world.backend)
  let lossy = with(world, fn(_) { backend })
  // Performed, and the commit that stores its result lost: the copy goes
  // on as one that stopped right there would.
  simulation.inject(hand, [LoseCommit])
  let assert StoreFailed(_) = listing.perform(lossy.system, call("n4"))
  assert simulation.injected(hand) == [LoseCommit]
  simulation.close(hand)
  assert called(world.calls) == [#(ids.of(call("n4"), into: "n4"), "hello")]
  // Begun, it is never performed again: no copy is offered it while its
  // patience runs, and a performance of it from an older listing runs
  // nothing.
  assert listing.pending(world.system) == []
  assert listing.perform(world.system, call("n4")) == Stale
  assert listing.perform(rival(world), call("n4")) == Stale
  // Once its patience lapsed, its result is uncertain: stored without
  // performing it, and heard once.
  memory.set(world.clock, to: lapsed(t0()))
  assert listing.pending(world.system) == [call("n4")]
  assert listing.perform(world.system, call("n4")) == Settled
  assert called(world.calls) == []
  assert listing.pending(world.system) == [line("n4", 2)]
  assert listing.perform(world.system, line("n4", 2)) == Settled
  let assert notices.Unsure(_) = notice(world, "n4")
  assert listing.pending(world.system) == []
  assert called(world.calls) == []
  // The send, the result stored, the result delivered.
  assert recorded(world, "n4") == 3
}

fn a_result_stored_with_its_reply_lost_is_delivered(rig: Rig) {
  let world = world(rig)
  send(world, "n4", "hello")
  let #(backend, hand) = simulation.faulty(world.backend)
  let lossy = with(world, fn(_) { backend })
  simulation.inject(hand, [LoseReply])
  let assert StoreFailed(_) = listing.perform(lossy.system, call("n4"))
  simulation.close(hand)
  // The result was stored: it is delivered, and the call is done.
  assert listing.pending(world.system) == [line("n4", 2)]
  assert listing.perform(world.system, line("n4", 2)) == Settled
  assert notice(world, "n4") == notices.Sent("receipt:hello")
  memory.set(world.clock, to: lapsed(t0()))
  assert listing.pending(world.system) == []
  assert called(world.calls) == [#(ids.of(call("n4"), into: "n4"), "hello")]
}

fn a_call_slower_than_a_claim_is_performed_once(rig: Rig) {
  let world = world(rig)
  send(world, "n5", "hello")
  let rival = rival(world)
  let seen = process.new_subject()
  // While the mailer performs it, the claim on it lapses, and another copy
  // lists work and performs the call itself, as from an older listing.
  meanwhile(world.during, fn() {
    memory.advance(world.clock, by: duration.minutes(1))
    process.send(seen, #(
      listing.pending(rival),
      system.perform(rival, call("n5")),
    ))
  })
  assert listing.perform(world.system, call("n5")) == Settled
  assert process.receive(seen, 0) == Ok(#([], Stale))
  assert called(world.calls) == [#(ids.of(call("n5"), into: "n5"), "hello")]
  assert listing.perform(world.system, line("n5", 2)) == Settled
  assert notice(world, "n5") == notices.Sent("receipt:hello")
  assert listing.pending(rival) == []
}

fn a_call_past_its_patience_is_uncertain_once_whoever_stores_it_first(
  rig: Rig,
) {
  let world = world(rig)
  send(world, "n7", "hang")
  let worker = process.new_subject()
  meanwhile(world.during, fn() { process.send(worker, process.self()) })
  let #(waiting, _) = performing(world.system, call("n7"))
  let assert Ok(worker) = process.receive(worker, 5000)
  // The patience lapses: the copy that waits stops its performer and
  // stores the call as uncertain, and another copy, finding the call
  // begun with its patience lapsed, stores it so as well. Whichever is
  // first stands; the other's is dropped, or finds the call done.
  memory.set(world.clock, to: lapsed(t0()))
  let rival = system.perform(rival(world), call("n7"))
  let assert Ok(#(waited, _)) = process.receive(waiting, 5000)
  assert case waited, rival {
    Settled, Stale -> True
    Dropped(came), Settled -> came == Error(Uncertain(outlasted))
    _, _ -> False
  }
  assert !process.is_alive(worker)
  assert called(world.calls) == [#(ids.of(call("n7"), into: "n7"), "hang")]
  assert listing.pending(world.system) == [line("n7", 2)]
  assert listing.perform(world.system, line("n7", 2)) == Settled
  let assert notices.Unsure(_) = notice(world, "n7")
  assert listing.pending(world.system) == []
  assert called(world.calls) == []
  // The send, the one result stored, the result delivered.
  assert recorded(world, "n7") == 3
}

/// Perform `work` in a process of its own, which answers on the subject
/// with what was done and how many messages were left in its mailbox.
fn performing(
  system: System(Origin),
  work: Work,
) -> #(Subject(#(system.Done, Int)), process.Pid) {
  let answer = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let done = system.perform(system, work)
      process.send(answer, #(done, mailbox(process.self())))
    })
  #(answer, pid)
}

/// Whether `pid` ends within a second.
fn ends(pid: process.Pid) -> Bool {
  let watched = process.monitor(pid)
  process.new_selector()
  |> process.select_specific_monitor(watched, fn(_) { Nil })
  |> process.selector_receive(1000)
  == Ok(Nil)
}

@external(erlang, "shire_conformance_ffi", "mailbox")
fn mailbox(pid: process.Pid) -> Int

fn a_performer_runs_in_a_process_of_its_own_that_ends_with_the_call(rig: Rig) {
  let world = world(rig)
  send(world, "n51", "hello")
  let worker = process.new_subject()
  meanwhile(world.during, fn() { process.send(worker, process.self()) })
  let #(waiting, waiter) = performing(world.system, call("n51"))
  // Settled, with nothing left in the mailbox of the process that waited.
  assert process.receive(waiting, 5000) == Ok(#(Settled, 0))
  let assert Ok(worker) = process.receive(worker, 0)
  // Not the process that performs the work, and gone once the call is.
  assert worker != waiter
  assert ends(worker)
  assert listing.perform(world.system, line("n51", 2)) == Settled
  assert notice(world, "n51") == notices.Sent("receipt:hello")
  // The send, the one result stored, the result delivered.
  assert recorded(world, "n51") == 3
}

fn a_performer_that_never_returns_is_stopped_at_its_patience(rig: Rig) {
  let world = world(rig)
  send(world, "n50", "hang")
  let worker = process.new_subject()
  meanwhile(world.during, fn() { process.send(worker, process.self()) })
  let #(waiting, _) = performing(world.system, call("n50"))
  let assert Ok(worker) = process.receive(worker, 5000)
  // A millisecond before its patience lapses, it still runs, and the copy
  // still waits on it: no other copy may take the call yet.
  memory.set(
    world.clock,
    to: timestamp.add(lapsed(t0()), duration.milliseconds(-1)),
  )
  assert process.receive(waiting, 300) == Error(Nil)
  assert process.is_alive(worker)
  assert listing.pending(rival(world)) == []
  // When it lapses, the performer is stopped and the call is uncertain,
  // stored at once; nothing it sent is left behind.
  memory.set(world.clock, to: lapsed(t0()))
  assert process.receive(waiting, 5000) == Ok(#(Settled, 0))
  assert !process.is_alive(worker)
  assert listing.perform(world.system, line("n50", 2)) == Settled
  assert notice(world, "n50") == notices.Unsure(outlasted)
  assert listing.pending(world.system) == []
  assert called(world.calls) == [#(ids.of(call("n50"), into: "n50"), "hang")]
}

fn a_performer_that_exits_or_loses_a_linked_process_leaves_its_call_uncertain(
  rig: Rig,
) {
  let world = world(rig)
  send(world, "n52", "exit")
  send(world, "n53", "link")
  // Neither ends the copy that waits: each is the call's result,
  // uncertain, with the reason.
  let #(exits, _) = performing(world.system, call("n52"))
  assert process.receive(exits, 5000) == Ok(#(Settled, 0))
  let #(links, _) = performing(world.system, call("n53"))
  assert process.receive(links, 5000) == Ok(#(Settled, 0))
  assert listing.perform(world.system, line("n52", 2)) == Settled
  assert listing.perform(world.system, line("n53", 2)) == Settled
  let assert notices.Unsure(exited) = notice(world, "n52")
  assert string.contains(exited, "what performs the call crashed")
  assert string.contains(exited, "the mailer exited")
  let assert notices.Unsure(linked) = notice(world, "n53")
  assert string.contains(linked, "what performs the call crashed")
  assert string.contains(linked, "a linked process died")
  assert listing.parked(world.system) == []
  assert listing.pending(world.system) == []
}

fn a_performer_ends_with_the_copy_that_waits_on_it(rig: Rig) {
  let world = world(rig)
  send(world, "n54", "hang")
  let worker = process.new_subject()
  meanwhile(world.during, fn() { process.send(worker, process.self()) })
  let #(_, waiter) = performing(world.system, call("n54"))
  let assert Ok(worker) = process.receive(worker, 5000)
  // The copy is killed while it waits, as a supervisor kills a driver
  // that outlasts its shutdown: its performer goes with it.
  process.kill(waiter)
  assert ends(worker)
  // The call stays begun, and is uncertain once its patience lapses, as a
  // dead copy's call is.
  assert listing.pending(world.system) == []
  memory.set(world.clock, to: lapsed(t0()))
  assert listing.perform(world.system, call("n54")) == Settled
  assert listing.perform(world.system, line("n54", 2)) == Settled
  let assert notices.Unsure(_) = notice(world, "n54")
  assert called(world.calls) == [#(ids.of(call("n54"), into: "n54"), "hang")]
}

/// A manual time for a driver: nothing wakes it but a nudge or the test.
fn manual(slept: Subject(Int)) -> driver.Time {
  driver.Time(after: fn(milliseconds, _) { process.send(slept, milliseconds) })
}

fn a_driver_stops_a_performer_at_its_patience_and_goes_on(rig: Rig) {
  let world = world(rig)
  send(world, "n60", "hang")
  send(world, "n61", "hello")
  let worker = process.new_subject()
  meanwhile(world.during, fn() { process.send(worker, process.self()) })
  let slept = process.new_subject()
  let assert Ok(started) =
    driver.start(world.system, driver.defaults(), manual(slept))
  let assert Ok(worker) = process.receive(worker, 5000)
  // While it waits on the call, the driver does not answer, and asking it
  // costs the asker no more than the time it gives.
  assert driver.status(started.data, 100) == Error(Nil)
  // At the patience, the call is uncertain, and the driver goes on with
  // the other call and the results, then rests.
  memory.set(world.clock, to: lapsed(t0()))
  let assert Ok(_) = process.receive(slept, 5000)
  assert !process.is_alive(worker)
  assert notice(world, "n60") == notices.Unsure(outlasted)
  assert notice(world, "n61") == notices.Sent("receipt:hello")
  let assert Ok(driver.Status(settled: 4, ..)) =
    driver.status(started.data, 1000)
  // Nothing the call sent is left in the driver's mailbox.
  assert mailbox(started.pid) == 0
  driver.stop(started.data, 1000)
}

fn a_driver_stopped_while_it_waits_on_a_call_stops_once_the_call_is_uncertain(
  rig: Rig,
) {
  let world = world(rig)
  send(world, "n62", "hang")
  let worker = process.new_subject()
  meanwhile(world.during, fn() { process.send(worker, process.self()) })
  let slept = process.new_subject()
  let assert Ok(started) =
    driver.start(world.system, driver.defaults(), manual(slept))
  let assert Ok(worker) = process.receive(worker, 5000)
  // A stop waits for the round in progress, and the call in it, at most
  // its patience: the asker is not held past the time it gives.
  driver.stop(started.data, 100)
  assert process.is_alive(started.pid)
  memory.set(world.clock, to: lapsed(t0()))
  assert ends(started.pid)
  assert !process.is_alive(worker)
  assert listing.pending(world.system) == [line("n62", 2)]
  assert listing.perform(world.system, line("n62", 2)) == Settled
  assert notice(world, "n62") == notices.Unsure(outlasted)
}

fn a_driver_killed_while_it_waits_on_a_call_takes_its_performer_with_it(
  rig: Rig,
) {
  let world = world(rig)
  send(world, "n63", "hang")
  let worker = process.new_subject()
  meanwhile(world.during, fn() { process.send(worker, process.self()) })
  let slept = process.new_subject()
  let assert Ok(started) =
    driver.start(world.system, driver.defaults(), manual(slept))
  process.unlink(started.pid)
  let assert Ok(worker) = process.receive(worker, 5000)
  process.kill(started.pid)
  assert ends(worker)
  memory.set(world.clock, to: lapsed(t0()))
  assert listing.perform(world.system, call("n63")) == Settled
  assert listing.perform(world.system, line("n63", 2)) == Settled
  let assert notices.Unsure(_) = notice(world, "n63")
}

fn a_call_whose_beginning_is_not_known_is_never_performed(rig: Rig) {
  let world = world(rig)
  send(world, "n8", "hello")
  send(world, "n9", "hello")
  let #(backend, hand) = simulation.faulty(world.backend)
  let lossy = with(world, fn(_) { backend })
  // The beginning written, and its answer lost: the copy does not know it
  // began the call, so it does not perform it.
  simulation.inject(hand, [LoseAnswer(BeginCall)])
  let assert StoreFailed(_) = listing.perform(lossy.system, call("n8"))
  assert simulation.injected(hand) == [LoseAnswer(BeginCall)]
  assert called(world.calls) == []
  // Begun, the call is not performed by anyone, and is uncertain once its
  // patience lapsed: lost to nobody.
  assert listing.perform(lossy.system, call("n8")) == Stale
  // A beginning that failed before it was written leaves the call as it
  // was: performed on the next try.
  simulation.inject(hand, [Fail(BeginCall)])
  let assert StoreFailed(_) = listing.perform(lossy.system, call("n9"))
  assert called(world.calls) == []
  assert listing.perform(lossy.system, call("n9")) == Settled
  assert called(world.calls) == [#(ids.of(call("n9"), into: "n9"), "hello")]
  simulation.close(hand)
  memory.set(world.clock, to: lapsed(t0()))
  assert listing.perform(world.system, call("n8")) == Settled
  assert listing.perform(world.system, line("n8", 2)) == Settled
  let assert notices.Unsure(_) = notice(world, "n8")
  assert called(world.calls) == []
}

fn a_begun_call_has_a_result_once_its_patience_lapses(rig: Rig) {
  let world = world(rig)
  send(world, "n10", "hello")
  send(world, "n11", "hello")
  let #(backend, hand) = simulation.faulty(world.backend)
  let lossy = with(world, fn(_) { backend })
  // A copy begins both calls and loses both results: as a copy that stops
  // after beginning them would, it leaves them begun.
  simulation.inject(hand, [LoseCommit])
  let assert StoreFailed(_) = listing.perform(lossy.system, call("n10"))
  simulation.inject(hand, [LoseCommit])
  let assert StoreFailed(_) = listing.perform(lossy.system, call("n11"))
  let other = rival(world)
  // Until the patience lapses nothing is offered, to any copy, and every
  // copy wakes when it lapses.
  memory.set(
    world.clock,
    to: timestamp.add(lapsed(t0()), duration.milliseconds(-1)),
  )
  assert listing.pending(other) == []
  assert listing.pending(lossy.system) == []
  assert system.next_wake(other) == Ok(option.Some(lapsed(t0())))
  assert system.next_wake(lossy.system) == Ok(option.Some(lapsed(t0())))
  // When it lapses, any copy takes each call at once, the copy that began
  // it as well: so a result is stored within the patience and the time a
  // copy takes to look.
  memory.set(world.clock, to: lapsed(t0()))
  let assert Ok([first]) = system.pending(other, at_most: 1)
  let assert Ok([second]) = system.pending(lossy.system, at_most: 1)
  assert list.sort([first, second], fn(a, b) {
      string.compare(string.inspect(a), string.inspect(b))
    })
    == [call("n10"), call("n11")]
  assert system.perform(other, first) == Settled
  assert system.perform(lossy.system, second) == Settled
  assert called(world.calls)
    == [
      #(ids.of(call("n10"), into: "n10"), "hello"),
      #(ids.of(call("n11"), into: "n11"), "hello"),
    ]
  simulation.close(hand)
}

fn a_taken_call_is_completed_later(rig: Rig) {
  let world = world(rig)
  send(world, "n40", "take:it")
  let id = ids.of(call("n40"), into: "n40")
  // The performer takes it: nothing is stored, and nothing is offered.
  assert listing.perform(world.system, call("n40")) == system.CallTaken
  assert called(world.calls) == [#(id, "take:it")]
  assert listing.pending(world.system) == []
  // The outside completes it: its result is the call's answer.
  assert system.complete(
      world.system,
      notices.mailer(),
      call: id,
      came: Ok("receipt:later"),
    )
    == system.Completed
  assert listing.pending(world.system) == [line("n40", 2)]
  assert listing.perform(world.system, line("n40", 2)) == Settled
  assert notice(world, "n40") == notices.Sent("receipt:later")
  // Again with the same: completed; with another: dropped.
  assert system.complete(
      world.system,
      notices.mailer(),
      call: id,
      came: Ok("receipt:later"),
    )
    == system.Completed
  assert system.complete(
      world.system,
      notices.mailer(),
      call: id,
      came: Error(Failed("bounced")),
    )
    == system.Superseded
  assert listing.pending(world.system) == []
  assert called(world.calls) == []
}

fn a_completion_names_a_call_begun(rig: Rig) {
  let world = world(rig)
  send(world, "n41", "hello")
  let id = ids.of(call("n41"), into: "n41")
  // Not begun yet; not a call's id; another outside.
  assert system.complete(
      world.system,
      notices.mailer(),
      call: id,
      came: Ok("x"),
    )
    == system.NoSuchCall
  assert system.complete(
      world.system,
      notices.mailer(),
      call: contract.id("n41"),
      came: Ok("x"),
    )
    == system.NoSuchCall
  assert called(world.calls) == []
}

fn a_taken_call_past_its_patience_is_uncertain_and_a_late_completion_dropped(
  rig: Rig,
) {
  let world = world(rig)
  send(world, "n42", "take:slow")
  let id = ids.of(call("n42"), into: "n42")
  assert listing.perform(world.system, call("n42")) == system.CallTaken
  memory.set(world.clock, to: lapsed(t0()))
  assert listing.pending(world.system) == [call("n42")]
  assert listing.perform(world.system, call("n42")) == Settled
  assert system.complete(
      world.system,
      notices.mailer(),
      call: id,
      came: Ok("late"),
    )
    == system.Superseded
  assert listing.perform(world.system, line("n42", 2)) == Settled
  let assert notices.Unsure(_) = notice(world, "n42")
  assert called(world.calls) == [#(id, "take:slow")]
}

fn a_call_not_done_is_watched_as_behind(rig: Rig) {
  let world = world(rig)
  send(world, "n31", "hello")
  let assert Ok(watch) = system.watch(world.system)
  assert list.map(watch.lag, fn(lag) { #(lag.reader, lag.source, lag.lines) })
    == [#(contract.name("notices"), contract.name("notices"), 1)]
  assert listing.perform(world.system, call("n31")) == Settled
  assert listing.perform(world.system, line("n31", 2)) == Settled
  let assert Ok(watch) = system.watch(world.system)
  assert watch.lag == []
}

fn a_second_call_is_not_held_behind_a_begun_one(rig: Rig) {
  let world = world(rig)
  send(world, "n30", "first")
  // A copy begins the first call and loses its result: the call stays
  // begun for the mailer's patience.
  let #(backend, hand) = simulation.faulty(world.backend)
  let lossy = with(world, fn(_) { backend })
  simulation.inject(hand, [LoseCommit])
  let assert StoreFailed(_) = listing.perform(lossy.system, call("n30"))
  simulation.close(hand)
  assert called(world.calls) == [#(ids.of(call("n30"), into: "n30"), "first")]
  // The notice calls again: its second call is performed at once, not
  // after the first one's patience.
  assert system.send(
      world.notices,
      contract.id("again-n30"),
      origin.a_test(),
      notices.Send("n30", "second"),
    )
    == Applied(Nil)
  assert listing.pending(world.system) == [call_at("n30", 2)]
  assert listing.perform(world.system, call_at("n30", 2)) == Settled
  assert called(world.calls)
    == [#(ids.of(call_at("n30", 2), into: "n30"), "second")]
}

fn rules_that_call_again_on_an_uncertain_result_make_a_new_call(rig: Rig) {
  let world = world(rig)
  send(world, "n12", "again:hello")
  // The first call crashes: its result is uncertain, and these rules call
  // the mailer again, under a call of its own.
  assert listing.perform(world.system, call("n12")) == Settled
  assert listing.perform(world.system, line("n12", 2)) == Settled
  assert listing.pending(world.system) == [call_at("n12", 3)]
  assert listing.perform(world.system, call_at("n12", 3)) == Settled
  assert listing.perform(world.system, line("n12", 4)) == Settled
  assert notice(world, "n12") == notices.Sent("receipt:hello")
  let first = ids.of(call("n12"), into: "n12")
  let second = ids.of(call_at("n12", 3), into: "n12")
  assert first != second
  assert called(world.calls) == [#(first, "again:hello"), #(second, "hello")]
}

fn a_result_heard_with_nobody_to_perform_it_is_a_start_problem(rig: Rig) {
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(
      notices.definition(rig.storage(rig, fn(_) { notices.initial() })),
    )
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let assert Error(problems) = system.start(plan, on: backend)
  assert problems
    == [NoPerformer(state_machine: contract.name("notices"), outside: "mailer")]
}

fn an_outside_performed_twice_is_a_start_problem(rig: Rig) {
  let calls = process.new_subject()
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(
      notices.definition(rig.storage(rig, fn(_) { notices.initial() })),
    )
  let during = during()
  let plan =
    plan
    |> system.performs(notices.mailer(), with: mailer(calls, during))
    |> system.performs(notices.mailer(), with: mailer(calls, during))
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let assert Error(problems) = system.start(plan, on: backend)
  assert problems == [PerformedTwice(outside: "mailer")]
}

fn calling_an_outside_without_hearing_its_result_writes_nothing(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(notices.deaf(rig.storage(rig, fn(_) { notices.initial() })))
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
      state_machine: contract.name("notices"),
      partition: contract.partition("n1"),
    )
    == Ok(memory.Snapshot([], [], []))
}

/// Perform what is pending until nothing is.
fn drain(world: World) -> Nil {
  case listing.pending(world.system) {
    [] -> Nil
    pending -> {
      list.each(pending, fn(work) { system.perform(world.system, work) })
      drain(world)
    }
  }
}

fn a_result_set_aside_is_retried_without_calling_again(rig: Rig) {
  let world = world(rig)
  send(world, "n6", "hold")
  drain(world)
  let assert [
    system.ParkedWork(
      work: parked,
      why: work.SetAside("a result came for a notice held"),
      tries: 1,
      ..,
    ),
  ] = listing.parked(world.system)
  assert system.send(
      world.notices,
      contract.id("release-n6"),
      origin.a_test(),
      notices.Release("n6"),
    )
    == Applied(Nil)
  assert system.retry(world.system, parked) == Ok(Nil)
  drain(world)
  assert notice(world, "n6") == notices.Sent("receipt:hold")
  assert listing.parked(world.system) == []
  // Performed once: the retry delivered the result as stored, and did not
  // call the mailer again. The parked work was the result's delivery.
  assert parked == line("n6", 2)
  assert called(world.calls) == [#(ids.of(call("n6"), into: "n6"), "hold")]
}
