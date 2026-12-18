//// What the store keeps once work closes. History stays: records, lines,
//// and the tracks of work a person parked or skipped. A row only open work
//// needed goes when the work closes: an answer owed once it is settled, an
//// outside call's row once its result is stored or a person passed it over,
//// and the track of work tried again once the work passes. Every answer
//// stays what it was: a command sent again hears its record, a late
//// completion is refused as before, and reconciliation finds nothing. An
//// operator sees how many rows each table holds (`system.watch`).

import gleam/list
import gleam/option.{None}
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied, Owed}
import shire/backend.{type Backend}
import shire/contract.{type Id}
import shire/memory
import shire/simulation.{RefuseTurn}
import shire/system.{type System, CallTaken, Retrying, Settled, Stale}
import shire/work.{type Work, Deliver, Fire, LineId, TimerId}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/counter
import shire_conformance/support/desk.{Decide, Own, Request, Yes}
import shire_conformance/support/ids
import shire_conformance/support/ledger
import shire_conformance/support/listing
import shire_conformance/support/notices
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(an_operator_sees_how_many_rows_each_table_holds),
    scenario.of(a_settled_answer_leaves_no_row_and_is_heard_from_its_record),
    scenario.of(a_stored_result_leaves_no_call_row_and_answers_stay_the_same),
    scenario.of(a_call_passed_over_leaves_no_row_and_keeps_its_skip),
    scenario.of(work_tried_again_that_passes_leaves_no_track),
    scenario.of(parked_and_skipped_work_keep_their_tracks),
  ]
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

/// The rows `state_machine` holds in `table`, as the system's watch says.
fn rows(system: System(Origin), state_machine: String, table: String) -> Int {
  let assert Ok(watch) = system.watch(system)
  let assert [size] =
    list.filter(watch.sizes, fn(size) {
      size.state_machine == contract.name(state_machine) && size.table == table
    })
  size.rows
}

fn clean(system: System(Origin)) -> system.Report {
  let assert Ok(report) = system.reconcile(system, duration.minutes(1), [])
  assert report.violations == []
  report
}

// The desk: answers owed.

fn desk_on(
  rig: Rig,
  backend: Backend,
) -> #(
  System(Origin),
  system.StateMachine(
    desk.State,
    desk.Command,
    desk.Timer,
    desk.Verdict,
    Nil,
    Origin,
  ),
) {
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(desk.definition(rig.storage(rig, fn(_) { desk.initial() })))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(desk) = system.get(started, handle)
  #(started, desk)
}

fn an_operator_sees_how_many_rows_each_table_holds(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(started, desk) = desk_on(rig, backend)
  let tables = fn() {
    let assert Ok(watch) = system.watch(started)
    list.map(watch.sizes, fn(size) {
      #(contract.name_text(size.state_machine), size.table, size.rows)
    })
  }
  assert tables()
    == [
      #("desk", "partitions", 0),
      #("desk", "records", 0),
      #("desk", "outbox", 0),
      #("desk", "timers", 0),
      #("desk", "places", 0),
      #("desk", "calls", 0),
      #("desk", "owed", 0),
      #("desk", "marks", 0),
      #("desk", "edges", 0),
      #("desk", "tracks", 0),
      #("desk", "documents", 0),
    ]
  // A request: its partition, its record, its state, the lapse it arms, and
  // the answer it owes.
  assert system.send(
      desk,
      contract.id("r1"),
      origin.a_test(),
      Request("d", "t1"),
    )
    == Owed
  assert system.send(
      desk,
      contract.id("r2"),
      origin.a_test(),
      Request("e", "t1"),
    )
    == Owed
  assert tables()
    == [
      #("desk", "partitions", 2),
      #("desk", "records", 2),
      #("desk", "outbox", 0),
      #("desk", "timers", 2),
      #("desk", "places", 0),
      #("desk", "calls", 0),
      #("desk", "owed", 2),
      #("desk", "marks", 0),
      #("desk", "edges", 0),
      #("desk", "tracks", 0),
      #("desk", "documents", 2),
    ]
}

fn a_settled_answer_leaves_no_row_and_is_heard_from_its_record(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(started, desk) = desk_on(rig, backend)
  let send = fn(id, command) {
    system.send(desk, contract.id(id), origin.a_test(), command)
  }
  assert send("r1", Request("d", "t1")) == Owed
  assert rows(started, "desk", "owed") == 1
  assert send("d1", Decide("d", "t1", True, Own)) == Applied(Yes)
  // Settled: owed no more, and no row of it is kept.
  assert system.owed(started) == Ok([])
  assert rows(started, "desk", "owed") == 0
  // Sent again, it hears the answer its record keeps, as before; and so
  // after a restart.
  assert send("r1", Request("d", "t1")) == Applied(Yes)
  let #(again, desk) = desk_on(rig, backend)
  assert system.send(
      desk,
      contract.id("r1"),
      origin.a_test(),
      Request("d", "t1"),
    )
    == Applied(Yes)
  assert rows(again, "desk", "owed") == 0
  let report = clean(again)
  assert report.owed == []
}

// The notices: outside calls.

type Notices {
  Notices(
    rig: Rig,
    backend: Backend,
    clock: memory.Clock,
    system: System(Origin),
    notices: system.StateMachine(
      notices.State,
      notices.Command,
      shire.NoTimer,
      Nil,
      notices.Refusal,
      Origin,
    ),
  )
}

/// The notices on `backend`, read by the release `release` (`notices.later`
/// reads every input), performed by a mailer that takes every call whose
/// text starts with "take:" and answers the rest.
fn notices_on(
  rig: Rig,
  backend: Backend,
  clock: memory.Clock,
  later: Bool,
) -> Notices {
  let storage = rig.storage(rig, fn(_) { notices.initial() })
  let #(definition, mailer) = case later {
    False -> #(notices.definition(storage), notices.mailer())
    True -> #(notices.later(storage), notices.later_mailer())
  }
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(definition)
  let plan =
    system.performs(plan, mailer, with: fn(_id: Id, text) {
      case text {
        "take:" <> _ -> system.Taken
        _ -> system.Finished(Ok("receipt:" <> text))
      }
    })
  let options =
    system.Options(
      ..system.defaults(),
      max_attempts: 2,
      pause: duration.seconds(1),
      longest_pause: duration.seconds(8),
    )
  let assert Ok(started) = system.start_with(plan, on: backend, options:)
  let assert Ok(state_machine) = system.get(started, handle)
  Notices(rig, backend, clock, started, state_machine)
}

fn notices_world(rig: Rig) -> Notices {
  let clock = memory.clock(at: t0())
  notices_on(rig, rig.backend(rig, clock), clock, False)
}

fn send_notice(world: Notices, notice: String, text: String) -> Nil {
  assert system.send(
      world.notices,
      contract.id("send-" <> notice),
      origin.a_test(),
      notices.Send(notice, text),
    )
    == Applied(Nil)
  Nil
}

/// The call the notice `notice` wrote first.
fn call(notice: String) -> Work {
  work.Call(LineId(contract.name("notices"), contract.partition(notice), 1))
}

fn call_line(notice: String) -> work.LineId {
  LineId(contract.name("notices"), contract.partition(notice), 1)
}

/// The delivery of the notice's second line, its call's result.
fn result_line(notice: String) -> Work {
  Deliver(
    contract.name("notices"),
    LineId(contract.name("notices"), contract.partition(notice), 2),
  )
}

fn complete(world: Notices, notice: String, came) -> system.Completion {
  system.complete(
    world.system,
    notices.mailer(),
    call: ids.of(call(notice), into: notice),
    came:,
  )
}

fn a_stored_result_leaves_no_call_row_and_answers_stay_the_same(rig: Rig) {
  let world = notices_world(rig)
  // Performed: its result stored, and its row gone in the same commit.
  send_notice(world, "n1", "hello")
  assert rows(world.system, "notices", "calls") == 1
  assert listing.perform(world.system, call("n1")) == Settled
  assert rows(world.system, "notices", "calls") == 0
  assert listing.perform(world.system, result_line("n1")) == Settled
  // Taken, and completed later.
  send_notice(world, "n2", "take:it")
  assert listing.perform(world.system, call("n2")) == CallTaken
  assert rows(world.system, "notices", "calls") == 1
  assert complete(world, "n2", Ok("receipt:later")) == system.Completed
  assert rows(world.system, "notices", "calls") == 0
  // A late or repeated completion is answered as before, and stores
  // nothing: the same is completed, another superseded; and so after a
  // restart.
  assert complete(world, "n2", Ok("receipt:later")) == system.Completed
  assert complete(world, "n2", Error(contract.Failed("no")))
    == system.Superseded
  let world = notices_on(rig, world.backend, world.clock, False)
  assert complete(world, "n2", Ok("receipt:later")) == system.Completed
  assert complete(world, "n2", Error(contract.Failed("no")))
    == system.Superseded
  // Neither call is offered, begun, or stored again.
  assert listing.perform(world.system, call("n1")) == Stale
  assert listing.perform(world.system, call("n2")) == Stale
  let claim =
    backend.Claim(
      holder: "a copy",
      now: memory.now(world.clock),
      until: timestamp.add(memory.now(world.clock), duration.minutes(1)),
    )
  assert world.backend.begin_call(
      contract.name("notices"),
      call_line("n2"),
      claim,
    )
    == Ok(backend.NotBegun)
  // Each result is delivered once.
  assert listing.pending(world.system) == [result_line("n2")]
  assert listing.perform(world.system, result_line("n2")) == Settled
  assert listing.perform(world.system, result_line("n1")) == Stale
  assert listing.pending(world.system) == []
  let report = clean(world.system)
  assert report.trying == []
  assert rows(world.system, "notices", "calls") == 0
}

fn a_call_passed_over_leaves_no_row_and_keeps_its_skip(rig: Rig) {
  let world = notices_world(rig)
  send_notice(world, "n3", "unreadable")
  let assert Retrying(at:, ..) = listing.perform(world.system, call("n3"))
  memory.set(world.clock, to: at)
  let assert system.Parked(_) = listing.perform(world.system, call("n3"))
  assert rows(world.system, "notices", "calls") == 1
  assert system.skip(world.system, call("n3"), by: "ana", because: "a test")
    == Ok(Nil)
  // Passed over: its row is gone, and the record of the skip stays.
  assert rows(world.system, "notices", "calls") == 0
  assert rows(world.system, "notices", "tracks") == 1
  let assert Ok(option.Some(work.Track(status: work.Skipped(by: "ana", ..), ..))) =
    world.backend.track(call("n3"))
  assert listing.perform(world.system, call("n3")) == Stale
  let world = notices_on(rig, world.backend, world.clock, True)
  assert listing.perform(world.system, result_line("n3")) == Settled
  let report = clean(world.system)
  assert list.map(report.skipped, fn(one) { one.work }) == [call("n3")]
}

// Work tried again.

type Tabs {
  Tabs(
    system: System(Origin),
    lossy: System(Origin),
    hand: simulation.Faulty,
    clock: memory.Clock,
    backend: Backend,
    tabs: system.StateMachine(
      tabs.Tab,
      tabs.Command,
      tabs.Timer,
      Nil,
      tabs.Refusal,
      Origin,
    ),
  )
}

fn tabs_world(rig: Rig) -> Tabs {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let #(plan, _) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, fn(_) { counter.initial() }),
      ),
    )
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let #(faulty, hand) = simulation.faulty(backend)
  let assert Ok(lossy) = system.start(plan, on: faulty)
  Tabs(started, lossy, hand, clock, backend, tabs)
}

fn work_tried_again_that_passes_leaves_no_track(rig: Rig) {
  let world = tabs_world(rig)
  let send = fn(id, command) {
    assert system.send(world.tabs, contract.id(id), origin.a_test(), command)
      == Applied(Nil)
  }
  send("c1", tabs.Open("t1"))
  send("c2", tabs.Add("t1", 5))
  // The counter's delivery of the amount meets a busy lock: tried again.
  let assert [delivery] =
    list.filter(listing.pending(world.system), fn(work) {
      case work {
        Deliver(reader, _) -> reader == contract.name("counter")
        _ -> False
      }
    })
  simulation.inject(world.hand, [RefuseTurn(simulation.LockBusy)])
  let assert Retrying(at:, ..) = listing.perform(world.lossy, delivery)
  let assert Ok(option.Some(work.Track(tries: 1, status: work.Open, ..))) =
    world.backend.track(delivery)
  assert rows(world.system, "counter", "tracks") == 1
  memory.set(world.clock, to: at)
  assert listing.perform(world.system, delivery) == Settled
  assert world.backend.track(delivery) == Ok(None)
  assert rows(world.system, "counter", "tracks") == 0
  // The counter's summary meets a busy lock when it fires: tried again.
  memory.advance(world.clock, by: duration.hours(1))
  let summary =
    Fire(TimerId(
      contract.name("counter"),
      contract.partition("t1"),
      "summarize|t1",
      1,
    ))
  simulation.inject(world.hand, [RefuseTurn(simulation.LockBusy)])
  let assert Retrying(at:, ..) = listing.perform(world.lossy, summary)
  assert rows(world.system, "counter", "tracks") == 1
  memory.set(world.clock, to: at)
  assert listing.perform(world.system, summary) == Settled
  assert world.backend.track(summary) == Ok(None)
  assert rows(world.system, "counter", "tracks") == 0
  simulation.close(world.hand)
  // A call whose input this release cannot read, read by a later one.
  let notices = notices_world(rig)
  send_notice(notices, "n4", "unreadable")
  let assert Retrying(at:, ..) = listing.perform(notices.system, call("n4"))
  assert rows(notices.system, "notices", "tracks") == 1
  memory.set(notices.clock, to: at)
  let later = notices_on(rig, notices.backend, notices.clock, True)
  assert listing.perform(later.system, call("n4")) == Settled
  assert notices.backend.track(call("n4")) == Ok(None)
  assert rows(later.system, "notices", "tracks") == 0
  assert rows(later.system, "notices", "calls") == 0
  let _ = clean(world.system)
  let report = clean(later.system)
  assert report.trying == []
}

fn parked_and_skipped_work_keep_their_tracks(rig: Rig) {
  let world = notices_world(rig)
  send_notice(world, "n5", "unreadable")
  send_notice(world, "n6", "unreadable")
  list.each([call("n5"), call("n6")], fn(work) {
    let assert Retrying(at:, ..) = listing.perform(world.system, work)
    memory.set(world.clock, to: at)
    let assert system.Parked(_) = listing.perform(world.system, work)
  })
  assert rows(world.system, "notices", "tracks") == 2
  assert system.skip(world.system, call("n6"), by: "ana", because: "a test")
    == Ok(Nil)
  // The parked call waits for a person; the skipped one is the record of
  // what a person did: both keep their tracks.
  assert rows(world.system, "notices", "tracks") == 2
  let assert Ok(option.Some(work.Track(status: work.Parked(..), ..))) =
    world.backend.track(call("n5"))
  let assert Ok(option.Some(work.Track(status: work.Skipped(..), ..))) =
    world.backend.track(call("n6"))
  let report = clean(world.system)
  assert list.map(report.parked, fn(one) { one.work }) == [call("n5")]
  assert list.map(report.skipped, fn(one) { one.work }) == [call("n6")]
}
