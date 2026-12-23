//// This module contains the code to run the sql queries defined in
//// `./src/lanes/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `last` query
/// defined in `./src/lanes/sql/last.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type LastRow {
  LastRow(last: Int)
}

/// Runs the `last` query
/// defined in `./src/lanes/sql/last.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn last(
  db: pog.Connection,
  name: String,
) -> Result(pog.Returned(LastRow), pog.QueryError) {
  let decoder = {
    use last <- decode.field(0, decode.int)
    decode.success(LastRow(last:))
  }

  "SELECT last FROM lanes.logs WHERE name = $1
"
  |> pog.query
  |> pog.parameter(pog.text(name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_last` query
/// defined in `./src/lanes/sql/put_last.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_last(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO lanes.logs (name, last) VALUES ($1, $2)
ON CONFLICT (name) DO UPDATE SET last = excluded.last
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `queued` query
/// defined in `./src/lanes/sql/queued.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type QueuedRow {
  QueuedRow(id: String, command: String)
}

/// The items in the queue.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn queued(
  db: pog.Connection,
) -> Result(pog.Returned(QueuedRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use command <- decode.field(1, decode.string)
    decode.success(QueuedRow(id:, command:))
  }

  "-- The items in the queue.
SELECT id, command FROM lanes.shire_pending
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `refused` query
/// defined in `./src/lanes/sql/refused.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type RefusedRow {
  RefusedRow(command: String)
}

/// The items that arrived after a later one of their instance.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn refused(
  db: pog.Connection,
) -> Result(pog.Returned(RefusedRow), pog.QueryError) {
  let decoder = {
    use command <- decode.field(0, decode.string)
    decode.success(RefusedRow(command:))
  }

  "-- The items that arrived after a later one of their instance.
SELECT command FROM lanes.shire_journal WHERE machine = 'log' AND result <> 'ok'
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}
