//// The driver: it runs a started system to rest, sleeps until the next
//// thing falls due, wakes when nudged, backs off while the store fails,
//// and stops. Its time is a manual clock: nothing here sleeps for real.

import canton.{Applied}
import canton/backend.{type Backend, Backend, StoreDown}
import canton/contract
import canton/driver.{Status}
import canton/memory
import canton/system.{type System}
import gleam/erlang/process.{type Subject}
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import support/counter
import support/ledger
import support/origin.{type Origin}
import support/rig
import support/tabs

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

/// A sleep the driver asked for: how long, and what wakes it.
type Asked {
  Asked(milliseconds: Int, wake: fn() -> Nil)
}

/// A manual time: each sleep asked for is sent to `asked`, and nothing
/// wakes the driver but the test. The driver measures by the backend's
/// clock.
fn manual(asked: Subject(Asked)) -> driver.Time {
  driver.Time(after: fn(milliseconds, wake) {
    process.send(asked, Asked(milliseconds, wake))
  })
}

/// Whether `done` holds after at most `times` more sleeps.
fn sleeps_until(asked: Subject(Asked), done: fn() -> Bool, times: Int) -> Bool {
  case times {
    0 -> False
    _ -> {
      let _ = next_sleep(asked)
      done() || sleeps_until(asked, done, times - 1)
    }
  }
}

/// The next sleep asked for.
fn next_sleep(asked: Subject(Asked)) -> Asked {
  let assert Ok(asked) = process.receive(asked, 5000)
  asked
}

fn options() -> driver.Options {
  driver.Options(..driver.defaults(), longest_sleep: duration.hours(2))
}

type World {
  World(
    system: System(Origin),
    tabs: system.Context(
      tabs.Tab,
      tabs.Command,
      tabs.Signal,
      Nil,
      tabs.Refusal,
      Origin,
    ),
    counter: system.Context(
      counter.State,
      counter.Command,
      counter.Signal,
      Nil,
      counter.Refusal,
      Origin,
    ),
    clock: memory.Clock,
  )
}

fn world(rig: rig.Rig, change: fn(Backend) -> Backend) -> World {
  let clock = memory.clock(at: t0())
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", rig.storage(rig, tabs.initial())))
  let plan = ledger.joins(plan, rig.storage(rig, []))
  let #(plan, counter) =
    system.add(
      plan,
      counter.definition("counter", "tabs", rig.storage(rig, counter.initial())),
    )
  let assert Ok(started) =
    system.start(plan, on: change(rig.backend(rig, clock)))
  let assert Ok(tabs) = system.get(started, tabs)
  let assert Ok(counter) = system.get(started, counter)
  World(system: started, tabs:, counter:, clock:)
}

fn add(world: World, id: String, amount: Int) -> Nil {
  assert system.send(
      world.tabs,
      contract.id(id),
      origin.a_test(),
      tabs.Add("t1", amount),
    )
    == Applied(Nil)
}

fn open(world: World) -> Nil {
  assert system.send(
      world.tabs,
      contract.id("o"),
      origin.a_test(),
      tabs.Open("t1"),
    )
    == Applied(Nil)
}

fn seen(world: World) -> List(Int) {
  case system.read(world.counter, contract.partition("t1")) {
    Ok(state) -> state.seen
    Error(_) -> []
  }
}

pub fn a_driver_runs_the_work_to_rest_and_sleeps_until_the_next_timer_test() {
  use rig <- rig.each()
  let world = world(rig, fn(backend) { backend })
  open(world)
  add(world, "a1", 5)
  let asked = process.new_subject()
  let assert Ok(started) = driver.start(world.system, options(), manual(asked))
  // It performs the delivery, then sleeps until the counter's timer, an
  // hour on.
  let sleep = next_sleep(asked)
  assert seen(world) == [5]
  assert sleep.milliseconds == 3_600_000
  let assert Ok(Status(done: 2, failures: 0, last_error: None, ..)) =
    driver.status(started.data, 1000)
  // The hour passes: the timer fires, and it sleeps with nothing armed.
  memory.advance(world.clock, by: duration.hours(1))
  sleep.wake()
  let sleep = next_sleep(asked)
  assert sleep.milliseconds == 7_200_000
  let assert Ok(armed) = system.armed(world.counter, contract.partition("t1"))
  assert armed == []
  driver.stop(started.data, 1000)
  assert !process.is_alive(started.pid)
}

pub fn a_driver_measures_its_sleep_by_the_backends_clock_test() {
  use rig <- rig.each()
  let world = world(rig, fn(backend) { backend })
  open(world)
  add(world, "a1", 5)
  let asked = process.new_subject()
  // The time given the driver schedules its wake-ups and nothing else:
  // how long it sleeps, and until when, are by the backend's clock.
  let assert Ok(started) = driver.start(world.system, options(), manual(asked))
  let sleep = next_sleep(asked)
  assert sleep.milliseconds == 3_600_000
  let assert Ok(Status(sleeping_until: Some(until), ..)) =
    driver.status(started.data, 1000)
  assert until == timestamp.add(t0(), duration.hours(1))
  driver.stop(started.data, 1000)
}

pub fn a_nudge_wakes_a_sleeping_driver_test() {
  use rig <- rig.each()
  let world = world(rig, fn(backend) { backend })
  let asked = process.new_subject()
  let assert Ok(started) = driver.start(world.system, options(), manual(asked))
  let first = next_sleep(asked)
  assert first.milliseconds == 7_200_000
  open(world)
  add(world, "a1", 5)
  driver.nudge(started.data)
  let _ = next_sleep(asked)
  assert seen(world) == [5]
  // The sleep the nudge cut short wakes nothing when it ends.
  first.wake()
  let assert Ok(Status(done: 2, ..)) = driver.status(started.data, 1000)
  assert process.receive(asked, 0) == Error(Nil)
  driver.stop(started.data, 1000)
}

pub fn a_driver_backs_off_while_the_store_fails_test() {
  use rig <- rig.each()
  // The store fails the first eight rounds.
  let surveys = count_new()
  let world =
    world(rig, fn(backend) {
      Backend(..backend, survey: fn(reader, names, at_most, claim) {
        case count_up(surveys) <= 8 {
          True -> Error(StoreDown("away"))
          False -> backend.survey(reader, names, at_most, claim)
        }
      })
    })
  open(world)
  add(world, "a1", 5)
  let asked = process.new_subject()
  let assert Ok(started) = driver.start(world.system, options(), manual(asked))
  let #(pauses, last) = backoffs(asked, 8)
  assert pauses == [10, 20, 40, 80, 160, 320, 500, 500]
  let assert Ok(Status(
    failures: 8,
    last_error: Some(_),
    backoff: Some(backoff),
    done: 0,
    ..,
  )) = driver.status(started.data, 1000)
  assert backoff == duration.milliseconds(500)
  // It heals: the work is done, and the backoff is gone.
  last.wake()
  let last = next_sleep(asked)
  assert last.milliseconds == 3_600_000
  assert seen(world) == [5]
  let assert Ok(Status(last_error: None, backoff: None, failures: 8, ..)) =
    driver.status(started.data, 1000)
  driver.stop(started.data, 1000)
}

type Count

@external(erlang, "canton_test_ffi", "count_new")
fn count_new() -> Count

@external(erlang, "canton_test_ffi", "count_up")
fn count_up(count: Count) -> Int

/// The pauses of `n` backoffs, each but the last woken at once, and the
/// last.
fn backoffs(asked: Subject(Asked), n: Int) -> #(List(Int), Asked) {
  let sleep = next_sleep(asked)
  case n {
    1 -> #([sleep.milliseconds], sleep)
    _ -> {
      sleep.wake()
      let #(pauses, last) = backoffs(asked, n - 1)
      #([sleep.milliseconds, ..pauses], last)
    }
  }
}

// The lossy notice of a commit.

pub fn a_commit_is_noticed_after_it_commits_and_a_failing_notice_changes_nothing_test() {
  use rig <- rig.each()
  let noticed = process.new_subject()
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", rig.storage(rig, tabs.initial())))
  let plan = ledger.joins(plan, rig.storage(rig, []))
  let options =
    system.Options(
      ..system.defaults(),
      on_commit: Some(fn(context, partition) {
        process.send(noticed, #(
          contract.name_text(context),
          contract.partition_text(partition),
        ))
        panic as "a notice that fails"
      }),
    )
  let assert Ok(started) =
    system.start_with(
      plan,
      on: rig.backend(rig, memory.clock(at: t0())),
      options:,
    )
  let assert Ok(tabs) = system.get(started, tabs)
  // The notice fails; the turn applied all the same.
  assert system.send(tabs, contract.id("o"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert process.receive(noticed, 1000) == Ok(#("tabs", "t1"))
  // A command sent again is answered from its record: nothing commits,
  // and nothing is noticed.
  assert system.send(tabs, contract.id("o"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert process.receive(noticed, 0) == Error(Nil)
}

pub fn a_named_driver_is_nudged_by_each_commit_test() {
  use rig <- rig.each()
  let name = process.new_name("driver")
  let clock = memory.clock(at: t0())
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", rig.storage(rig, tabs.initial())))
  let plan = ledger.joins(plan, rig.storage(rig, []))
  let #(plan, counter) =
    system.add(
      plan,
      counter.definition("counter", "tabs", rig.storage(rig, counter.initial())),
    )
  let assert Ok(started) =
    system.start_with(
      plan,
      on: rig.backend(rig, clock),
      options: system.Options(
        ..system.defaults(),
        on_commit: Some(fn(_, _) { driver.nudge(process.named_subject(name)) }),
      ),
    )
  let world =
    World(
      system: started,
      tabs: {
        let assert Ok(tabs) = system.get(started, tabs)
        tabs
      },
      counter: {
        let assert Ok(counter) = system.get(started, counter)
        counter
      },
      clock:,
    )
  let asked = process.new_subject()
  let assert Ok(running) =
    driver.start(
      started,
      driver.Options(..options(), name: Some(name)),
      manual(asked),
    )
  let first = next_sleep(asked)
  assert first.milliseconds == 7_200_000
  // Nobody wakes it but the commits: after each, it runs and sleeps.
  open(world)
  add(world, "a1", 5)
  assert sleeps_until(asked, fn() { seen(world) == [5] }, 10)
  driver.stop(running.data, 1000)
}

// A stop.

/// The plan the world runs, and its handles.
fn world_plan(
  rig: rig.Rig,
) -> #(
  system.Plan(Origin),
  system.Handle(tabs.Tab, tabs.Command, tabs.Signal, Nil, tabs.Refusal),
) {
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", rig.storage(rig, tabs.initial())))
  let plan = ledger.joins(plan, rig.storage(rig, []))
  let #(plan, _) =
    system.add(
      plan,
      counter.definition("counter", "tabs", rig.storage(rig, counter.initial())),
    )
  #(plan, tabs)
}

pub fn a_stopped_driver_gives_back_the_work_it_took_and_did_not_do_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  // In its second phase, every turn and every read of a track fails: what
  // the driver takes then, it cannot do.
  let phase = count_new()
  let inner = rig.backend(rig, clock)
  let failing = fn() { count_of(phase) == 1 }
  let backend =
    Backend(
      ..inner,
      turn: fn(context, partition, entry, work) {
        case failing() {
          True -> Error(StoreDown("away"))
          False -> inner.turn(context, partition, entry, work)
        }
      },
      track: fn(work) {
        case failing() {
          True -> Error(StoreDown("away"))
          False -> inner.track(work)
        }
      },
    )
  let #(plan, tabs) = world_plan(rig)
  let assert Ok(one) = system.start(plan, on: backend)
  let assert Ok(other) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(one, tabs)
  assert system.send(tabs, contract.id("o"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert system.send(
      tabs,
      contract.id("a1"),
      origin.a_test(),
      tabs.Add("t1", 5),
    )
    == Applied(Nil)
  // The store fails for the driver: it takes the work and cannot do it.
  let _ = count_up(phase)
  let asked = process.new_subject()
  let assert Ok(started) = driver.start(one, options(), manual(asked))
  let _ = next_sleep(asked)
  let assert Ok(Status(failures: 1, ..)) = driver.status(started.data, 1000)
  // While it runs, the work is its own.
  assert system.pending(other, at_most: 10) == Ok([])
  // It stops: what it took and did not do is offered to the other copy at
  // once, by the same clock.
  let _ = count_up(phase)
  driver.stop(started.data, 1000)
  let assert Ok(work) = system.pending(other, at_most: 10)
  assert work != []
}

@external(erlang, "canton_test_ffi", "count_of")
fn count_of(count: Count) -> Int

pub fn a_nudge_to_a_driver_that_does_not_run_is_dropped_test() {
  use rig <- rig.each()
  let world = world(rig, fn(backend) { backend })
  // A name no driver was ever registered under.
  driver.nudge(process.named_subject(process.new_name("nobody")))
  // A driver that ran under a name, and stopped.
  let name = process.new_name("driver")
  let asked = process.new_subject()
  let assert Ok(started) =
    driver.start(
      world.system,
      driver.Options(..options(), name: Some(name)),
      manual(asked),
    )
  let _ = next_sleep(asked)
  driver.stop(started.data, 1000)
  driver.nudge(process.named_subject(name))
  driver.nudge(started.data)
}

pub fn the_status_and_stop_of_a_driver_that_does_not_run_crash_nobody_test() {
  use rig <- rig.each()
  let world = world(rig, fn(backend) { backend })
  // A name no driver was ever registered under.
  let nobody = process.named_subject(process.new_name("nobody"))
  assert driver.status(nobody, 100) == Error(Nil)
  driver.stop(nobody, 100)
  // A driver that ran under a name, and stopped.
  let name = process.new_name("driver")
  let asked = process.new_subject()
  let assert Ok(started) =
    driver.start(
      world.system,
      driver.Options(..options(), name: Some(name)),
      manual(asked),
    )
  let _ = next_sleep(asked)
  let assert Ok(Status(..)) = driver.status(started.data, 1000)
  driver.stop(started.data, 1000)
  assert driver.status(process.named_subject(name), 100) == Error(Nil)
  assert driver.status(started.data, 100) == Error(Nil)
  driver.stop(process.named_subject(name), 100)
  driver.stop(started.data, 100)
}
