//// What an application's times become in whole milliseconds, and back.

import folio/codec
import folio/context
import folio/error
import folio/internal/moment
import folio/port
import folio/runtime
import folio/schedule
import folio/workflow
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp

const at = timestamp.from_unix_seconds_and_nanoseconds

/// Whole milliseconds go through unchanged, and anything finer goes up, also
/// before 1970.
pub fn a_finer_part_is_rounded_up_test() -> Nil {
  use #(seconds, nanoseconds, ms) <- list.each([
    #(0, 0, 0),
    #(0, 1, 1),
    #(0, 1_000_000, 1),
    #(0, 1_000_001, 2),
    #(1, 999_000_001, 2000),
    #(-1, 999_000_000, -1),
    #(-1, 998_999_999, -1),
    #(-1, 999_000_001, 0),
    #(1_766_428_200, 123_456_789, 1_766_428_200_124),
  ])
  assert moment.unix(at(seconds, nanoseconds)) == ms
  assert moment.milliseconds(duration.add(
      duration.seconds(seconds),
      duration.nanoseconds(nanoseconds),
    ))
    == ms
}

pub fn milliseconds_come_back_test() -> Nil {
  use ms <- list.each([
    0, 1, 999, 1000, 1_766_428_200_123, 9_223_372_036_854_775_807, -1, -1001,
  ])
  assert moment.unix(moment.timestamp(ms)) == ms
}

/// `wake` is due at the time that it is sent, and answers the time of its turn.
fn waking() {
  let #(ctx, wake) =
    workflow.apart(
      context.new("waking"),
      "wake",
      identity: codec.unit,
      key: fn(_) { Nil },
      command: codec.option(codec.timestamp),
      answer: codec.timestamp,
      refusal: codec.unit,
    )
  let #(ctx, alarm) = workflow.deadline(ctx, "alarm", of: wake, to: wake)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        wake,
        port.none(),
        decide: fn(_, _, _, now) { workflow.Accept(now, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(step, _) {
          case step.command {
            Some(due) -> [workflow.arm(alarm, None, due:)]
            None -> []
          }
        },
      ),
    )
    |> context.build
  #(runtime.memory(definition, Nil), wake)
}

/// The turn that
/// takes the deadline is never before the time that was asked for.
pub fn a_deadline_is_never_early_test() -> Nil {
  let #(store, wake) = waking()
  let due = at(5, 1)
  let assert Ok(#(store, _)) = runtime.submit(store, "a", wake, Some(due))
  let assert Ok(store) = runtime.at(store, at(5, 0))
  let assert Ok([]) = runtime.ready(store, 1)
  // The clock rounds as the deadline does, so its own time is late enough.
  let assert Ok(store) = runtime.at(store, due)
  let assert Ok([ticket]) = runtime.ready(store, 1)
  assert runtime.due(ticket) == at(5, 1_000_000)
  let assert Ok(#(store, _)) = runtime.deliver(store, ticket)
  let assert Ok(Some(audit)) = runtime.audit_delivery(store, runtime.id(ticket))
  assert audit.time == at(5, 1_000_000)
}

pub fn a_deadline_before_1970_is_refused_test() -> Nil {
  let #(store, wake) = waking()
  let assert Error(error.Invalid(_)) =
    runtime.submit(store, "a", wake, Some(at(-1, 0)))
  // Less than a millisecond before is 1970.
  let assert Ok(_) = runtime.submit(store, "a", wake, Some(at(-1, 999_999_999)))
  Nil
}

pub fn a_time_is_written_as_text_test() -> Nil {
  let written = codec.encode(codec.timestamp, _)
  assert written(at(1_766_428_200, 250_000_000))
    == Ok("2025-12-22T18:30:00.25Z")
  use time <- list.each([at(0, 1), at(253_402_300_799, 999_999_999), at(-5, 7)])
  let assert Ok(text) = written(time)
  assert codec.decode(codec.timestamp, text) == Ok(time)
}

pub fn a_time_has_one_text_test() -> Nil {
  let read = codec.decode(codec.timestamp, _)
  use text <- list.each([
    "2025-12-22T18:30:00+00:00", "2025-12-22t18:30:00Z", "2025-12-22 18:30:00Z",
    "2025-12-22T18:30:00.250Z", "2025-12-22T18:30:00.1234567891Z", "2025-12-22",
    "1766428200", "",
  ])
  assert read(text) == Error(Nil)
}

/// A year that the text has no room for is refused before it is written.
pub fn a_time_past_the_text_is_refused_test() -> Nil {
  use seconds <- list.each([
    253_402_300_800,
    9_223_372_036_854_775,
    -62_167_219_201,
  ])
  assert codec.encode(codec.timestamp, at(seconds, 0)) == Error(Nil)
}

/// The schedule of a failure is code: `Timestamp` has no literal.
pub fn a_shown_schedule_compiles_test() -> Nil {
  let shown =
    schedule.show(
      schedule.Failure(
        schedule.Broken("late"),
        [schedule.Submit("a"), schedule.Advance("waking", at(0, 5_000_000))],
        [schedule.Frame(schedule.Advance("waking", at(0, 5_000_000)), [])],
      ),
    )
  assert string.contains(
    shown,
    "[
  schedule.Submit(\"a\"),
  schedule.Advance(\"waking\", timestamp.from_unix_seconds_and_nanoseconds(0, 5000000)),
]",
  )
  assert string.contains(shown, "Advance(\"waking\", 1970-01-01T00:00:00.005Z)")
}
