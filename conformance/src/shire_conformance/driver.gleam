//// The driver: it runs a started system to rest, sleeps until the next
//// thing falls due, wakes when nudged, backs off while the store fails,
//// and stops. Its time is a manual clock: nothing here sleeps for real.

import gleam/dynamic
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/otp/system as otp_system
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied}
import shire/backend.{type Backend, Backend, StoreDown}
import shire/contract
import shire/driver.{Status}
import shire/memory
import shire/system.{type System}
import shire/work.{type Work}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/counter
import shire_conformance/support/desk
import shire_conformance/support/ledger
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_driver_runs_the_work_to_rest_and_sleeps_until_the_next_timer),
    scenario.of(a_driver_measures_its_sleep_by_the_backends_clock),
    scenario.of(a_nudge_wakes_a_sleeping_driver),
    scenario.of(a_driver_backs_off_while_the_store_fails),
    scenario.of(a_named_driver_is_nudged_by_whoever_sends),
    scenario.of(a_stopped_driver_gives_back_the_work_it_took_and_did_not_do),
    scenario.of(a_nudge_to_a_driver_that_does_not_run_is_dropped),
    scenario.of(the_status_and_stop_of_a_driver_that_does_not_run_crash_nobody),
    scenario.of(
      a_killed_supervised_driver_is_restarted_and_does_what_it_took_once,
    ),
    scenario.of(
      a_supervisor_that_stops_stops_its_driver_which_gives_back_its_work,
    ),
    scenario.of(a_supervised_driver_outlives_a_store_that_is_down),
    scenario.of(two_drivers_of_one_system_take_the_same_work_and_apply_it_once),
    scenario.of(a_second_driver_under_a_name_that_runs_is_refused),
    scenario.of(
      a_driver_lives_on_a_starter_that_ends_and_dies_with_one_that_fails,
    ),
    scenario.of(a_stopped_supervised_driver_stays_stopped),
    scenario.of(a_restarted_driver_is_nudged_through_its_name),
    scenario.of(a_round_stops_at_the_first_store_failure),
    scenario.of(a_burst_of_nudges_is_one_round),
  ]
}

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
    tabs: system.StateMachine(
      tabs.Tab,
      tabs.Command,
      tabs.Timer,
      Nil,
      tabs.Refusal,
      Origin,
    ),
    counter: system.StateMachine(
      counter.State,
      counter.Command,
      counter.Timer,
      Nil,
      counter.Refusal,
      Origin,
    ),
    clock: memory.Clock,
  )
}

fn world(rig: Rig, change: fn(Backend) -> Backend) -> World {
  let clock = memory.clock(at: t0())
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let #(plan, counter) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, fn(_) { counter.initial() }),
      ),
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
  case reads.state(world.counter, contract.partition("t1")) {
    Ok(state) -> state.seen
    Error(_) -> []
  }
}

fn a_driver_runs_the_work_to_rest_and_sleeps_until_the_next_timer(rig: Rig) {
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
  let assert Ok(armed) = reads.armed(world.counter, contract.partition("t1"))
  assert armed == []
  driver.stop(started.data, 1000)
  assert !process.is_alive(started.pid)
}

fn a_driver_measures_its_sleep_by_the_backends_clock(rig: Rig) {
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

fn a_nudge_wakes_a_sleeping_driver(rig: Rig) {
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

fn a_driver_backs_off_while_the_store_fails(rig: Rig) {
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

@external(erlang, "shire_conformance_ffi", "count_new")
fn count_new() -> Count

@external(erlang, "shire_conformance_ffi", "count_up")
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

fn a_named_driver_is_nudged_by_whoever_sends(rig: Rig) {
  let name = process.new_name("driver")
  let clock = memory.clock(at: t0())
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let #(plan, counter) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, fn(_) { counter.initial() }),
      ),
    )
  let assert Ok(started) = system.start(plan, on: rig.backend(rig, clock))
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
  // Nobody wakes it but whoever sends: after each nudge, it runs and
  // sleeps.
  open(world)
  driver.nudge(process.named_subject(name))
  add(world, "a1", 5)
  driver.nudge(process.named_subject(name))
  assert sleeps_until(asked, fn() { seen(world) == [5] }, 10)
  driver.stop(running.data, 1000)
}

// A stop.

/// The plan the world runs, and its handles.
fn world_plan(
  rig: Rig,
) -> #(
  system.Plan(Origin),
  system.Handle(tabs.Tab, tabs.Command, tabs.Timer, Nil, tabs.Refusal),
) {
  let #(plan, tabs) =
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
  #(plan, tabs)
}

fn a_stopped_driver_gives_back_the_work_it_took_and_did_not_do(rig: Rig) {
  let clock = memory.clock(at: t0())
  // In its second phase, every turn and every read of a track fails: what
  // the driver takes then, it cannot do.
  let phase = count_new()
  let inner = rig.backend(rig, clock)
  let failing = fn() { count_of(phase) == 1 }
  let backend =
    Backend(
      ..inner,
      turn: fn(state_machine, partition, entry, work) {
        case failing() {
          True -> Error(backend.Unanswered("away"))
          False -> inner.turn(state_machine, partition, entry, work)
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

@external(erlang, "shire_conformance_ffi", "count_of")
fn count_of(count: Count) -> Int

fn a_nudge_to_a_driver_that_does_not_run_is_dropped(rig: Rig) {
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

fn the_status_and_stop_of_a_driver_that_does_not_run_crash_nobody(rig: Rig) {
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

// Under a supervisor.

/// A driver that claimed work and was held before doing any of it: the
/// work it claimed, and what lets it go on.
type Seized {
  Seized(pid: Pid, work: List(Work), go: Subject(Nil))
}

/// The backend, whose `claim` holds the process that claims, once it has
/// claimed work, as often as `gate` was opened: the process tells
/// `seized` and waits to be let go, or killed.
fn seizing(backend: Backend, gate: Count, seized: Subject(Seized)) -> Backend {
  let held = count_new()
  Backend(..backend, claim: fn(reader, work, claim) {
    let claimed = backend.claim(reader, work, claim)
    case claimed {
      Ok([_, ..] as work) ->
        case count_of(gate) > count_of(held) {
          True -> {
            let _ = count_up(held)
            let go = process.new_subject()
            process.send(seized, Seized(process.self(), work, go))
            let assert Ok(Nil) = process.receive(go, 60_000)
            claimed
          }
          False -> claimed
        }
      _ -> claimed
    }
  })
}

fn next_seized(seized: Subject(Seized)) -> Seized {
  let assert Ok(seized) = process.receive(seized, 5000)
  seized
}

@external(erlang, "shire_conformance_ffi", "stop_process")
fn stop_process(pid: Pid) -> Nil

/// The world, with a desk beside it whose requests are owed until their
/// ticket lapses, an hour on.
type Desk =
  system.StateMachine(
    desk.State,
    desk.Command,
    desk.Timer,
    desk.Verdict,
    Nil,
    Origin,
  )

fn world_with_desk(rig: Rig, change: fn(Backend) -> Backend) -> #(World, Desk) {
  let clock = memory.clock(at: t0())
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let #(plan, counter) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, fn(_) { counter.initial() }),
      ),
    )
  let #(plan, desk) =
    system.add(
      plan,
      desk.definition(rig.storage(rig, fn(_) { desk.initial() })),
    )
  let assert Ok(started) =
    system.start(plan, on: change(rig.backend(rig, clock)))
  let assert Ok(tabs) = system.get(started, tabs)
  let assert Ok(counter) = system.get(started, counter)
  let assert Ok(desk) = system.get(started, desk)
  #(World(system: started, tabs:, counter:, clock:), desk)
}

fn turns(
  state_machine: system.StateMachine(s, c, t, a, r, Origin),
  partition: String,
) -> Int {
  let assert Ok(read) =
    system.read(state_machine, contract.partition(partition))
  read.turns
}

fn ask(desk: Desk, id: String) -> shire.Answer(desk.Verdict, Nil) {
  system.send(desk, contract.id(id), origin.a_test(), desk.Request("d", "t1"))
}

fn supervise(
  system: System(Origin),
  name: process.Name(driver.Message),
  asked: Subject(Asked),
) -> Pid {
  let assert Ok(started) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(driver.supervised(
      system,
      driver.Options(..options(), name: Some(name)),
      manual(asked),
    ))
    |> supervisor.start
  started.pid
}

fn a_killed_supervised_driver_is_restarted_and_does_what_it_took_once(
  rig: Rig,
) {
  let gate = count_new()
  let seized = process.new_subject()
  let #(world, desk) =
    world_with_desk(rig, fn(backend) { seizing(backend, gate, seized) })
  // A delivery waits, and an answer is owed until its ticket lapses.
  open(world)
  add(world, "a1", 5)
  assert ask(desk, "r1") == shire.Owed
  let name = process.new_name("driver")
  let asked = process.new_subject()
  let _ = count_up(gate)
  let sup = supervise(world.system, name, asked)
  // The driver claims the delivery and dies before doing it.
  let first = next_seized(seized)
  process.kill(first.pid)
  // Its supervisor starts another, which takes the same work at once, not
  // a claim later: it sleeps until the timers, an hour on, with the
  // delivery done once.
  let sleep = next_sleep(asked)
  assert sleep.milliseconds == 3_600_000
  assert seen(world) == [5]
  assert turns(world.counter, "t1") == 1
  let assert Ok(second) = process.named(name)
  assert second != first.pid
  // The hour passes: the driver claims the timers come due, and dies
  // before firing them.
  memory.advance(world.clock, by: duration.hours(1))
  let _ = count_up(gate)
  sleep.wake()
  let again = next_seized(seized)
  assert again.pid == second
  process.kill(again.pid)
  // The next one fires each once: the counter's summary, and the lapse
  // that answers what was owed.
  let sleep = next_sleep(asked)
  assert sleep.milliseconds == 7_200_000
  assert turns(world.counter, "t1") == 2
  assert turns(desk, "d") == 2
  let assert Ok(armed) = reads.armed(world.counter, contract.partition("t1"))
  assert armed == []
  assert system.owed(world.system) == Ok([])
  assert ask(desk, "r1") == shire.Applied(desk.No)
  stop_process(sup)
}

fn a_supervisor_that_stops_stops_its_driver_which_gives_back_its_work(
  rig: Rig,
) {
  let clock = memory.clock(at: t0())
  // In its second phase, every turn and every read of a track fails: what
  // the driver takes then, it cannot do.
  let phase = count_new()
  let inner = rig.backend(rig, clock)
  let failing = fn() { count_of(phase) == 1 }
  let backend =
    Backend(
      ..inner,
      turn: fn(state_machine, partition, entry, work) {
        case failing() {
          True -> Error(backend.Unanswered("away"))
          False -> inner.turn(state_machine, partition, entry, work)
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
  let _ = count_up(phase)
  let name = process.new_name("driver")
  let asked = process.new_subject()
  let sup = supervise(one, name, asked)
  // The driver takes the work and cannot do it; while it runs, the work
  // is its own.
  let _ = next_sleep(asked)
  let assert Ok(Status(failures: 1, ..)) =
    driver.status(process.named_subject(name), 1000)
  let assert Ok(pid) = process.named(name)
  assert system.pending(other, at_most: 10) == Ok([])
  // Its supervisor stops: the driver stops first, and what it took and
  // did not do is offered to the other copy at once, by the same clock.
  let _ = count_up(phase)
  stop_process(sup)
  assert !process.is_alive(pid)
  assert driver.status(process.named_subject(name), 100) == Error(Nil)
  let assert Ok(work) = system.pending(other, at_most: 10)
  assert work != []
}

fn a_supervised_driver_outlives_a_store_that_is_down(rig: Rig) {
  // The store does not answer until the test lets it.
  let up = count_new()
  let world =
    world(rig, fn(backend) {
      Backend(..backend, survey: fn(reader, names, at_most, claim) {
        case count_of(up) {
          0 -> Error(StoreDown("away"))
          _ -> backend.survey(reader, names, at_most, claim)
        }
      })
    })
  open(world)
  add(world, "a1", 5)
  let name = process.new_name("driver")
  let asked = process.new_subject()
  // Starting reads nothing from the store: the supervisor starts the
  // driver, which backs off, and is never restarted.
  let sup = supervise(world.system, name, asked)
  let assert Ok(pid) = process.named(name)
  let #(pauses, last) = backoffs(asked, 8)
  assert pauses == [10, 20, 40, 80, 160, 320, 500, 500]
  assert process.named(name) == Ok(pid)
  // The store comes back: the same driver does the work.
  let _ = count_up(up)
  last.wake()
  let _ = next_sleep(asked)
  assert seen(world) == [5]
  assert process.named(name) == Ok(pid)
  stop_process(sup)
}

fn two_drivers_of_one_system_take_the_same_work_and_apply_it_once(rig: Rig) {
  let gate = count_new()
  let seized = process.new_subject()
  let world = world(rig, fn(backend) { seizing(backend, gate, seized) })
  open(world)
  add(world, "a1", 5)
  // Two drivers of one started system are one copy: each is offered the
  // work the other claimed. Both claim the same work before either does
  // any of it.
  let _ = count_up(gate)
  let _ = count_up(gate)
  let one = process.new_subject()
  let other = process.new_subject()
  let assert Ok(first) = driver.start(world.system, options(), manual(one))
  let assert Ok(second) = driver.start(world.system, options(), manual(other))
  let a = next_seized(seized)
  let b = next_seized(seized)
  assert a.pid != b.pid
  assert a.work == b.work
  process.send(a.go, Nil)
  process.send(b.go, Nil)
  let _ = next_sleep(one)
  let _ = next_sleep(other)
  // Each piece applied once: the delivery's turn ran once.
  assert seen(world) == [5]
  assert turns(world.counter, "t1") == 1
  driver.stop(first.data, 1000)
  driver.stop(second.data, 1000)
}

fn a_second_driver_under_a_name_that_runs_is_refused(rig: Rig) {
  let world = world(rig, fn(backend) { backend })
  let name = process.new_name("driver")
  let asked = process.new_subject()
  let named = driver.Options(..options(), name: Some(name))
  let assert Ok(first) = driver.start(world.system, named, manual(asked))
  let assert Error(_) = driver.start(world.system, named, manual(asked))
  assert process.named(name) == Ok(first.pid)
  driver.stop(first.data, 1000)
}

/// A driver started by a process of its own, which tells its pid.
fn started_by_another(world: World, asked: Subject(Asked)) -> #(Pid, Pid) {
  let told = process.new_subject()
  let starter =
    process.spawn_unlinked(fn() {
      let assert Ok(started) =
        driver.start(world.system, options(), manual(asked))
      process.send(told, started.pid)
      process.sleep_forever()
    })
  let assert Ok(pid) = process.receive(told, 5000)
  #(starter, pid)
}

fn a_driver_lives_on_a_starter_that_ends_and_dies_with_one_that_fails(
  rig: Rig,
) {
  let world = world(rig, fn(backend) { backend })
  let asked = process.new_subject()
  // A starter that ends normally stops nobody.
  let #(starter, pid) = started_by_another(world, asked)
  let _ = next_sleep(asked)
  process.send_exit(starter)
  process.sleep(50)
  assert process.is_alive(pid)
  let _ = process.send_abnormal_exit(pid, "away")
  // A starter that fails takes its driver with it, for the same reason.
  let #(starter, pid) = started_by_another(world, asked)
  let _ = next_sleep(asked)
  let monitor = process.monitor(pid)
  process.send_abnormal_exit(starter, "gone")
  let assert Ok(process.ProcessDown(reason:, ..)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  assert reason == process.Abnormal(dynamic.string("gone"))
}

fn a_stopped_supervised_driver_stays_stopped(rig: Rig) {
  let world = world(rig, fn(backend) { backend })
  let name = process.new_name("driver")
  let asked = process.new_subject()
  let sup = supervise(world.system, name, asked)
  let _ = next_sleep(asked)
  let assert Ok(pid) = process.named(name)
  // A stop is final: its supervisor does not start another.
  driver.stop(process.named_subject(name), 1000)
  assert !process.is_alive(pid)
  process.sleep(100)
  assert process.named(name) == Error(Nil)
  assert process.receive(asked, 0) == Error(Nil)
  stop_process(sup)
}

fn a_restarted_driver_is_nudged_through_its_name(rig: Rig) {
  let world = world(rig, fn(backend) { backend })
  let name = process.new_name("driver")
  let asked = process.new_subject()
  let sup = supervise(world.system, name, asked)
  let _ = next_sleep(asked)
  let assert Ok(first) = process.named(name)
  process.kill(first)
  // The driver started in its place sleeps, and runs new work when
  // whoever sends nudges it by its name.
  let _ = next_sleep(asked)
  let assert Ok(second) = process.named(name)
  assert second != first
  open(world)
  add(world, "a1", 5)
  driver.nudge(process.named_subject(name))
  assert sleeps_until(asked, fn() { seen(world) == [5] }, 10)
  stop_process(sup)
}

fn a_round_stops_at_the_first_store_failure(rig: Rig) {
  // Once switched, the store is down: every turn and every read of a
  // track fails.
  let failing = count_new()
  let world =
    world(rig, fn(backend) {
      Backend(
        ..backend,
        turn: fn(state_machine, partition, entry, work) {
          case count_of(failing) {
            0 -> backend.turn(state_machine, partition, entry, work)
            _ -> Error(backend.Unanswered("away"))
          }
        },
        track: fn(work) {
          case count_of(failing) {
            0 -> backend.track(work)
            _ -> Error(StoreDown("away"))
          }
        },
      )
    })
  // Deliveries wait in two tabs, for the counter and for the ledger.
  open(world)
  add(world, "a1", 5)
  assert system.send(
      world.tabs,
      contract.id("o2"),
      origin.a_test(),
      tabs.Open("t2"),
    )
    == Applied(Nil)
  let _ = count_up(failing)
  let asked = process.new_subject()
  let assert Ok(started) = driver.start(world.system, options(), manual(asked))
  // The first piece fails the store: the round ends there, and backs off,
  // without performing the others.
  let sleep = next_sleep(asked)
  assert sleep.milliseconds == 10
  let assert Ok(Status(done: 1, failures: 1, ..)) =
    driver.status(started.data, 1000)
  driver.stop(started.data, 1000)
}

fn a_burst_of_nudges_is_one_round(rig: Rig) {
  let world = world(rig, fn(backend) { backend })
  let asked = process.new_subject()
  let assert Ok(started) = driver.start(world.system, options(), manual(asked))
  let _ = next_sleep(asked)
  let assert Ok(Status(rounds: 1, ..)) = driver.status(started.data, 1000)
  // Twenty nudges wait for it at once: one round answers them all.
  otp_system.suspend(started.pid)
  list.each(list.repeat(Nil, 20), fn(_) { driver.nudge(started.data) })
  otp_system.resume(started.pid)
  let _ = next_sleep(asked)
  let assert Ok(Status(rounds: 2, ..)) = driver.status(started.data, 1000)
  assert process.receive(asked, 100) == Error(Nil)
  driver.stop(started.data, 1000)
}
