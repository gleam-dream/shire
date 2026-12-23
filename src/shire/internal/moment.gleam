//// Applications see a `Timestamp` and a `Duration`; Shire stores and compares
//// whole milliseconds, in Unix time by the database's clock. A finer part is
//// rounded up on the way in: a deadline is never earlier than it was asked for,
//// and no wait is shorter.

import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}

pub fn timestamp(ms: Int) -> Timestamp {
  timestamp.add(timestamp.unix_epoch, duration.milliseconds(ms))
}

pub fn unix(moment: Timestamp) -> Int {
  timestamp.to_unix_seconds_and_nanoseconds(moment) |> up
}

pub fn milliseconds(duration: Duration) -> Int {
  duration.to_seconds_and_nanoseconds(duration) |> up
}

/// The nanoseconds are never negative.
fn up(parts: #(Int, Int)) -> Int {
  let #(seconds, nanoseconds) = parts
  seconds * 1000 + { nanoseconds + 999_999 } / 1_000_000
}
