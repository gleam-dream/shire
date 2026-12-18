//// Running a function in a process of its own, waited on until a deadline:
//// how an outside call's performer runs, so that one that hangs, exits,
//// or dies with a process it linked to never stops the copy that waits.
////
//// The waiting process monitors the one that runs, and a guard watches
//// both: when the waiting process ends first, killed in its wait, the
//// guard kills the running one, so that it never outlives its caller.
//// Past the deadline, the running process is killed and its end awaited;
//// what it sent before it ended is taken from the mailbox then, so that
//// nothing of it reaches the waiting process later.

import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

/// Why a function run apart gave nothing back.
pub type Stopped {
  /// The deadline came first: the process was killed.
  Outlasted
  /// The process ended without an answer, for this reason.
  Died(reason: String)
}

/// The longest the wait goes without looking at the clock: the deadline is
/// measured by the clock given, which a test may move by hand.
const look_every = 100

/// Run `run` in a process of its own, and wait for its answer until `now()`
/// reaches `until`.
pub fn run(
  run: fn() -> a,
  until until: Timestamp,
  now now: fn() -> Timestamp,
) -> Result(a, Stopped) {
  let answer = process.new_subject()
  let caller = process.self()
  let worker = process.spawn_unlinked(fn() { process.send(answer, run()) })
  let watched = process.monitor(worker)
  process.spawn_unlinked(fn() { guard(caller, worker) })
  let ended =
    process.new_selector()
    |> process.select_specific_monitor(watched, fn(down) { Error(down.reason) })
  case wait(process.select_map(ended, answer, Ok), until, now) {
    Ok(Ok(answered)) -> {
      process.demonitor_process(watched)
      Ok(answered)
    }
    Ok(Error(reason)) -> Error(Died(describe(reason)))
    Error(Nil) -> {
      process.kill(worker)
      // Its answer, if it sent one before it was killed, comes before
      // the news of its end: both are taken, and the answer dropped.
      let _ = process.selector_receive_forever(ended)
      let _ = process.receive(answer, 0)
      Error(Outlasted)
    }
  }
}

fn wait(
  from: process.Selector(a),
  until: Timestamp,
  now: fn() -> Timestamp,
) -> Result(a, Nil) {
  let left = duration.to_milliseconds(timestamp.difference(now(), until))
  case left > 0 {
    False -> Error(Nil)
    True ->
      case process.selector_receive(from, int.min(left, look_every)) {
        Ok(message) -> Ok(message)
        Error(Nil) -> wait(from, until, now)
      }
  }
}

/// Kill `worker` if `caller` ends first; end when either does.
fn guard(caller: Pid, worker: Pid) -> Nil {
  let callers = process.monitor(caller)
  let workers = process.monitor(worker)
  let caller_ended =
    process.new_selector()
    |> process.select_specific_monitor(callers, fn(_) { True })
    |> process.select_specific_monitor(workers, fn(_) { False })
    |> process.selector_receive_forever
  case caller_ended {
    True -> process.kill(worker)
    False -> process.demonitor_process(callers)
  }
}

fn describe(reason: process.ExitReason) -> String {
  case reason {
    process.Normal -> "exit: normal"
    process.Killed -> "exit: killed"
    process.Abnormal(reason) -> "exit: " <> string.inspect(reason)
  }
}
