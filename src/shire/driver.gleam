//// A driver runs a started system: a process that takes bounded work from
//// `system.pending`, performs it, and sleeps until the next thing falls
//// due or it is nudged. This module owns a long-lived process; the rest
//// of the library owns none, but for the one each outside call's performer
//// runs in, which a round waits on for at most the call's patience.
////
//// ```gleam
//// let assert Ok(started) = driver.start(system, driver.defaults(), driver.real_time())
//// driver.nudge(started.data)
//// driver.stop(started.data, 1000)
//// ```
////
//// - It takes at most `batch` pieces of work at a time, and performs each,
////   up to the first the store fails.
//// - When the store fails, it backs off, doubling from `least_backoff` to
////   `most_backoff`, and tries again; a round that does not fail resets the
////   backoff.
//// - With nothing to do, it sleeps until `system.next_wake`, at most
////   `longest_sleep`: other copies write work a nudge here never hears of,
////   so a driver looks again at least that often.
//// - `nudge` wakes it at once; a burst of nudges is one round. A nudge is
////   lossy, as any wake is: it only brings a look forward, and one to a
////   driver that does not run is dropped.
//// - Every instant it compares comes from the backend's clock, through
////   `system.now`. Only what schedules a wake-up is injected: `real_time`
////   for a service, a manual one for a test, which then sleeps for real
////   never.
//// - It stops after the round it is in, and lets go of the work it took
////   and did not do, so that another copy takes it at once: on `stop`, and
////   on an exit signal other than a normal one, such as its supervisor's
////   shutdown, whose reason it then exits with.

import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import shire/system.{type Done, type StoreError, type System, StoreFailed}
import shire/work.{type Work}

/// How a driver takes work and waits.
pub type Options {
  Options(
    /// The most work taken in one round.
    batch: Int,
    /// The first pause after a store failure.
    least_backoff: Duration,
    /// The longest pause after store failures in a row.
    most_backoff: Duration,
    /// The longest sleep with nothing to do.
    longest_sleep: Duration,
    /// A name to register the driver under, so that what starts before it,
    /// such as what sends commands, can nudge it:
    /// `nudge(process.named_subject(name))`.
    name: Option(process.Name(Message)),
  )
}

/// A batch of 100, backoff from 10 to 500 milliseconds, a look at least
/// every second, and no name.
pub fn defaults() -> Options {
  Options(
    batch: 100,
    least_backoff: duration.milliseconds(10),
    most_backoff: duration.milliseconds(500),
    longest_sleep: duration.seconds(1),
    name: None,
  )
}

/// How a driver schedules a wake-up: `after` calls its function once that
/// many milliseconds have passed. A driver calls `after` from its own
/// process and never blocks on it. How long to sleep it measures by the
/// backend's clock, never by one of its own.
pub type Time {
  Time(after: fn(Int, fn() -> Nil) -> Nil)
}

/// The runtime's timers.
pub fn real_time() -> Time {
  Time(after: apply_after)
}

@external(erlang, "shire_ffi", "apply_after")
fn apply_after(milliseconds: Int, then: fn() -> Nil) -> Nil

/// What a driver has done, as data.
pub type Status {
  Status(
    /// Rounds: takes from `system.pending`.
    rounds: Int,
    /// Pieces of work performed, whatever became of each.
    done: Int,
    /// Of those, the ones that settled.
    settled: Int,
    /// Of those, the ones that were stale: done already, by another copy.
    stale: Int,
    /// Of those, outside calls whose answer came after another result was
    /// stored, and was dropped.
    dropped: Int,
    /// Rounds the store failed in, all told.
    failures: Int,
    /// The last store failure, until a round does not fail.
    last_error: Option(StoreError),
    /// The pause after the last failure, while failures go on.
    backoff: Option(Duration),
    /// When it wakes next, if it sleeps.
    sleeping_until: Option(Timestamp),
  )
}

/// A message to a driver.
pub opaque type Message {
  Wake(generation: Int)
  Nudge
  Look(reply: Subject(Status))
  Stop(reply: Subject(Nil))
  Exited(process.ExitMessage)
}

type State(origin) {
  State(
    system: System(origin),
    options: Options,
    time: Time,
    self: Subject(Message),
    generation: Int,
    /// Whether a round is already on its way: a wake of the current
    /// generation sent, which a nudge has nothing to add to.
    queued: Bool,
    status: Status,
  )
}

/// A driver of a started system, linked to the calling process. Starting
/// reads nothing from the store, so a store that is down does not fail
/// it: the driver backs off.
pub fn start(
  system: System(origin),
  options: Options,
  time: Time,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(1000, fn(self) {
    // An exit signal, such as a supervisor's shutdown, comes as a message,
    // after the round in progress: the driver lets go of its work first.
    process.trap_exits(True)
    process.send(self, Wake(0))
    actor.initialised(State(
      system:,
      options:,
      time:,
      self:,
      generation: 0,
      queued: True,
      status: Status(
        rounds: 0,
        done: 0,
        settled: 0,
        stale: 0,
        dropped: 0,
        failures: 0,
        last_error: None,
        backoff: None,
        sleeping_until: None,
      ),
    ))
    |> actor.selecting(
      process.new_selector()
      |> process.select(self)
      |> process.select_trapped_exits(Exited),
    )
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(on_message)
  |> fn(builder) {
    case options.name {
      Some(name) -> actor.named(builder, name)
      None -> builder
    }
  }
  |> actor.start
}

/// A driver as a supervisor's child, restarted when it dies, never after
/// `stop`, which is final. Restarted, it
/// takes at once the work it had taken: what it claimed is its system's,
/// and a system is offered its own claims again. When the supervisor
/// stops, the driver stops as `stop` does, within the child's shutdown
/// timeout, 5 seconds unless `supervision.timeout` says otherwise.
pub fn supervised(
  system: System(origin),
  options: Options,
  time: Time,
) -> supervision.ChildSpecification(Subject(Message)) {
  supervision.worker(fn() { start(system, options, time) })
  |> supervision.restart(supervision.Transient)
}

/// Wake the driver now, to look for work. Safe to send to a driver that
/// does not run, stopped or never registered under its name: the nudge is
/// dropped, as any nudge may be.
pub fn nudge(driver: Subject(Message)) -> Nil {
  let _ = rescue(fn() { process.send(driver, Nudge) })
  Nil
}

@external(erlang, "shire_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)

@external(erlang, "shire_ffi", "exit_with")
fn exit(reason: process.ExitReason) -> a

/// What the driver has done, after the round it is in; `Error(Nil)` when
/// it does not run (stopped, or never registered under its name) or does
/// not answer within `within` milliseconds. Never a crash of the caller.
pub fn status(driver: Subject(Message), within: Int) -> Result(Status, Nil) {
  rescue(fn() { process.call(driver, within, Look) })
  |> result.replace_error(Nil)
}

/// Stop the driver after the round it is in, letting go of the work it
/// took and did not do (`system.release`), so that another copy takes it at
/// once. A driver that does not run is left as it is: never a crash of
/// the caller.
pub fn stop(driver: Subject(Message), within: Int) -> Nil {
  let _ = rescue(fn() { process.call(driver, within, Stop) })
  Nil
}

fn on_message(
  state: State(origin),
  message: Message,
) -> actor.Next(State(origin), Message) {
  case message {
    Look(reply) -> {
      process.send(reply, state.status)
      actor.continue(state)
    }
    Stop(reply) -> {
      // What it took and did not do goes to the other copies at once; if
      // the store does not answer, its claims lapse as any claim does.
      let _ = system.release(state.system)
      process.send(reply, Nil)
      actor.stop()
    }
    // A linked process that ends normally stops nobody, as without a trap.
    Exited(process.ExitMessage(reason: process.Normal, ..)) ->
      actor.continue(state)
    // Any other signal stops it, as it would without a trap, once it has
    // let go of its work; with the signal's reason, so that a supervisor
    // sees the shutdown it asked for.
    Exited(process.ExitMessage(reason:, ..)) -> {
      let _ = system.release(state.system)
      exit(reason)
    }
    // A wake of an earlier sleep, overtaken by a nudge or a round since.
    Wake(generation) if generation != state.generation -> actor.continue(state)
    Wake(_) -> actor.continue(round(State(..state, queued: False)))
    // A burst of nudges is one round: the first sends a wake, the rest
    // find it on its way.
    Nudge if state.queued -> actor.continue(state)
    Nudge -> actor.continue(again_now(state))
  }
}

/// One round: take work and perform it, up to the first piece the store
/// fails, then go again at once, back off, or sleep. What it took and did
/// not perform stays its own, and the next round is offered it again.
fn round(state: State(origin)) -> State(origin) {
  let options = state.options
  let status = state.status
  let taken =
    system.pending(state.system, at_most: int.max(options.batch, 1))
    |> result.map(performing(state.system, _, []))
  case taken {
    Error(error) -> failed(state, error)
    Ok(done) -> {
      let count = fn(wanted) { list.count(done, fn(one) { one == wanted }) }
      let status =
        Status(
          ..status,
          rounds: status.rounds + 1,
          done: status.done + list.length(done),
          settled: status.settled + count(system.Settled),
          stale: status.stale + count(system.Stale),
          dropped: status.dropped
            + list.count(done, fn(one) {
              case one {
                system.Dropped(_) -> True
                _ -> False
              }
            }),
        )
      let state = State(..state, status:)
      case first_failure(done) {
        Some(error) -> failed(state, error)
        None ->
          case done {
            [] -> idle(state)
            _ -> again_now(cleared(state))
          }
      }
    }
  }
}

/// Perform each piece of work in turn, until the store fails one.
fn performing(
  system: System(origin),
  work: List(Work),
  done: List(Done),
) -> List(Done) {
  case work {
    [] -> list.reverse(done)
    [one, ..rest] ->
      case system.perform(system, one) {
        StoreFailed(_) as failed -> list.reverse([failed, ..done])
        performed -> performing(system, rest, [performed, ..done])
      }
  }
}

fn first_failure(done: List(Done)) -> Option(StoreError) {
  list.find_map(done, fn(done) {
    case done {
      StoreFailed(error) -> Ok(error)
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}

fn cleared(state: State(origin)) -> State(origin) {
  State(
    ..state,
    status: Status(..state.status, last_error: None, backoff: None),
  )
}

/// The store failed: wait twice as long as last time, within the bounds.
fn failed(state: State(origin), error: StoreError) -> State(origin) {
  let options = state.options
  let backoff = case state.status.backoff {
    None -> options.least_backoff
    Some(last) -> least(duration.add(last, last), options.most_backoff)
  }
  let status =
    Status(
      ..state.status,
      failures: state.status.failures + 1,
      last_error: Some(error),
      backoff: Some(backoff),
    )
  sleep(State(..state, status:), duration.to_milliseconds(backoff))
}

/// Nothing was offered: sleep until the next thing falls due, at most the
/// longest sleep.
fn idle(state: State(origin)) -> State(origin) {
  let longest = duration.to_milliseconds(state.options.longest_sleep)
  case system.next_wake(state.system) {
    Error(error) -> failed(state, error)
    Ok(None) -> sleep(cleared(state), longest)
    Ok(Some(at)) -> {
      let now = system.now(state.system)
      let until = duration.to_milliseconds(timestamp.difference(now, at))
      sleep(cleared(state), int.clamp(until, min: 0, max: longest))
    }
  }
}

fn again_now(state: State(origin)) -> State(origin) {
  let generation = state.generation + 1
  process.send(state.self, Wake(generation))
  State(
    ..state,
    generation:,
    queued: True,
    status: Status(..state.status, sleeping_until: None),
  )
}

fn sleep(state: State(origin), for: Int) -> State(origin) {
  let generation = state.generation + 1
  let self = state.self
  state.time.after(for, fn() { process.send(self, Wake(generation)) })
  let until =
    timestamp.add(system.now(state.system), duration.milliseconds(for))
  State(
    ..state,
    generation:,
    status: Status(..state.status, sleeping_until: Some(until)),
  )
}

fn least(a: Duration, b: Duration) -> Duration {
  case duration.compare(a, b) {
    order.Gt -> b
    _ -> a
  }
}
