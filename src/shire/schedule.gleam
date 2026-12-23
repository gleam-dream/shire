//// What `shire/simulation` runs and what it tells, as plain values: a schedule
//// can be printed, compared, kept in a regression test and run again.
////
//// Only two things happen to a store: a turn commits, or its clock moves. So
//// a schedule says which turn commits next, and where a delivery that takes
//// several turns stops. A lost acknowledgement, a failed commit and a restarted
//// process are all `Cut`; a delay is an item not chosen yet, and another order
//// is another choice.

import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire/error.{type Fault}

/// One step of a schedule. A queued item is named after what queued it:
/// `o1.0` is the first effect of the call `o1`, and `o1.0:reply.2` the third
/// effect of the turn that took the reply to it. A name stays the same when
/// other steps are left out. A step that names nothing pending and due does
/// nothing.
pub type Action {
  /// Submit a call. A second time is a caller that lost the answer.
  Submit(call: String)
  /// Deliver a due item to the end.
  Deliver(item: String)
  /// Deliver a due item, and stop after this many commits.
  Cut(item: String, after: Int)
  /// Move one context's clock to a time. An earlier one does nothing.
  Advance(context: String, to: Timestamp)
  /// Deliver all that is left, moving the clocks to each deadline, and check
  /// the rule for a finished run.
  Settle
}

/// What one commit recorded. `again` is a step already done, in this run or
/// before it, which returned its receipt.
pub type Commit {
  Commit(
    context: String,
    turn: String,
    workflow: String,
    command: String,
    outcome: String,
    time: Timestamp,
    again: Bool,
  )
}

/// An action and its commits. `Settle` is followed by the actions it took.
pub type Frame {
  Frame(action: Action, commits: List(Commit))
}

pub type Problem {
  /// A rule did not hold; its own words. A schedule is shortened as long as it
  /// ends in the same words, so they should name things and not amounts.
  Broken(rule: String)
  /// In memory there is no contention, so any fault is a defect.
  Faulted(Fault)
  /// The application's code raised. `run` the schedule to see it.
  Raised
  /// A `Settle` was not done after 2,000 steps.
  Unsettled
}

/// Why a run ended early, with the schedule up to there. `run` gives the same
/// value for the same schedule.
pub type Failure {
  Failure(problem: Problem, schedule: List(Action), trace: List(Frame))
}

pub type Run(world) {
  Run(world: world, schedule: List(Action), trace: List(Frame))
}

/// The failure for a person: what broke, the schedule as Gleam code for a
/// regression test, and what every step did.
pub fn show(failure: Failure) -> String {
  let schedule =
    list.map(failure.schedule, fn(a) { "  schedule." <> code(a) <> ",\n" })
  let trace =
    list.map(failure.trace, fn(frame) {
      let commits =
        list.map(frame.commits, fn(c) {
          "    "
          <> c.context
          <> " at "
          <> written(c.time)
          <> ", "
          <> c.workflow
          <> ": "
          <> c.command
          <> " -> "
          <> c.outcome
          <> case c.again {
            True -> " (already recorded)"
            False -> ""
          }
          <> "\n"
        })
      "  " <> words(frame.action) <> "\n" <> string.concat(commits)
    })
  string.inspect(failure.problem)
  <> "\n\n[\n"
  <> string.concat(schedule)
  <> "]\n\n"
  <> string.concat(trace)
}

/// The action as an application can write it: a `Timestamp` is opaque.
fn code(action: Action) -> String {
  case action {
    Advance(context, to) -> {
      let #(seconds, nanoseconds) =
        timestamp.to_unix_seconds_and_nanoseconds(to)
      "Advance("
      <> string.inspect(context)
      <> ", timestamp.from_unix_seconds_and_nanoseconds("
      <> int.to_string(seconds)
      <> ", "
      <> int.to_string(nanoseconds)
      <> "))"
    }
    _ -> string.inspect(action)
  }
}

fn words(action: Action) -> String {
  case action {
    Advance(context, to) ->
      "Advance(" <> string.inspect(context) <> ", " <> written(to) <> ")"
    _ -> string.inspect(action)
  }
}

fn written(time: Timestamp) -> String {
  timestamp.to_rfc3339(time, duration.seconds(0))
}
