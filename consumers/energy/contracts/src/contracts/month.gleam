//// A month, counted from January of the year 0. So there is no month 13 to write
//// down, and the next month is one more.

import gleam/time/calendar.{Date, TimeOfDay}
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

pub type Month {
  Month(count: Int)
}

/// The month that comes after a time.
pub fn after(time: Timestamp) -> Month {
  let #(Date(year:, month:, ..), _) =
    timestamp.to_calendar(time, duration.empty)
  // January is 1 there, so this is the next month already.
  Month(year * 12 + calendar.month_to_int(month))
}

/// Its first moment, in UTC.
pub fn start(month: Month) -> Timestamp {
  let assert Ok(name) = calendar.month_from_int(month.count % 12 + 1)
  timestamp.from_calendar(
    Date(month.count / 12, name, 1),
    TimeOfDay(0, 0, 0, 0),
    duration.empty,
  )
}
