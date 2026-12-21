//// This module contains the code to run the sql queries defined in
//// `./src/reminders/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `count` query
/// defined in `./src/reminders/sql/count.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CountRow {
  CountRow(count: Int)
}

/// Runs the `count` query
/// defined in `./src/reminders/sql/count.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn count(
  db: pog.Connection,
  item: String,
) -> Result(pog.Returned(CountRow), pog.QueryError) {
  let decoder = {
    use count <- decode.field(0, decode.int)
    decode.success(CountRow(count:))
  }

  "SELECT count FROM reminders.counts WHERE item = $1
"
  |> pog.query
  |> pog.parameter(pog.text(item))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_count` query
/// defined in `./src/reminders/sql/put_count.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_count(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO reminders.counts (item, count) VALUES ($1, $2)
ON CONFLICT (item) DO UPDATE SET count = excluded.count
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `schedule` query
/// defined in `./src/reminders/sql/schedule.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn schedule(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO reminders.reviews (item) VALUES ($1)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `scheduled` query
/// defined in `./src/reminders/sql/scheduled.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ScheduledRow {
  ScheduledRow(found: Bool)
}

/// Runs the `scheduled` query
/// defined in `./src/reminders/sql/scheduled.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn scheduled(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(ScheduledRow), pog.QueryError) {
  let decoder = {
    use found <- decode.field(0, decode.bool)
    decode.success(ScheduledRow(found:))
  }

  "SELECT EXISTS (SELECT 1 FROM reminders.reviews WHERE item = $1) AS \"found!\"
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
