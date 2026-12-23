//// This application keeps its times as whole milliseconds since 1970, in
//// `bigint` columns. Shire's are a `Timestamp`.

import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

pub fn timestamp(ms: Int) -> Timestamp {
  timestamp.add(timestamp.unix_epoch, duration.milliseconds(ms))
}

pub fn unix(time: Timestamp) -> Int {
  timestamp.difference(timestamp.unix_epoch, time) |> duration.to_milliseconds
}
