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

/// A manual time: `now` is the clock's; each sleep asked for is sent to
/// `asked`, and nothing wakes the driver but the test.
fn manual(clock: memory.Clock, asked: Subject(Asked)) -> driver.Time {
  driver.Time(now: fn() { memory.now(clock) }, after: fn(milliseconds, wake) {
    process.send(asked, Asked(milliseconds, wake))
  })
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
    tabs: system.Context(tabs.Tab, tabs.Command, Nil, tabs.Refusal, Origin),
    counter: system.Context(
      counter.State,
      counter.Command,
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
  let assert Ok(started) =
    driver.start(world.system, options(), manual(world.clock, asked))
  // It performs the delivery, then sleeps until the counter's timer, an
  // hour on.
  let sleep = next_sleep(asked)
  assert seen(world) == [5]
  assert sleep.milliseconds == 3_600_000
  let assert Status(done: 2, failures: 0, last_error: None, ..) =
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

pub fn a_nudge_wakes_a_sleeping_driver_test() {
  use rig <- rig.each()
  let world = world(rig, fn(backend) { backend })
  let asked = process.new_subject()
  let assert Ok(started) =
    driver.start(world.system, options(), manual(world.clock, asked))
  let first = next_sleep(asked)
  assert first.milliseconds == 7_200_000
  open(world)
  add(world, "a1", 5)
  driver.nudge(started.data)
  let _ = next_sleep(asked)
  assert seen(world) == [5]
  // The sleep the nudge cut short wakes nothing when it ends.
  first.wake()
  let assert Status(done: 2, ..) = driver.status(started.data, 1000)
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
  let assert Ok(started) =
    driver.start(world.system, options(), manual(world.clock, asked))
  let #(pauses, last) = backoffs(asked, 8)
  assert pauses == [10, 20, 40, 80, 160, 320, 500, 500]
  let assert Status(
    failures: 8,
    last_error: Some(_),
    backoff: Some(backoff),
    done: 0,
    ..,
  ) = driver.status(started.data, 1000)
  assert backoff == duration.milliseconds(500)
  // It heals: the work is done, and the backoff is gone.
  last.wake()
  let last = next_sleep(asked)
  assert last.milliseconds == 3_600_000
  assert seen(world) == [5]
  let assert Status(last_error: None, backoff: None, failures: 8, ..) =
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
