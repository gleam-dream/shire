//// This module contains the code to run the sql queries defined in
//// `./src/recovery/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `changes` query
/// defined in `./src/recovery/sql/changes.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ChangesRow {
  ChangesRow(changes: Int)
}

/// Runs the `changes` query
/// defined in `./src/recovery/sql/changes.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn changes(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(ChangesRow), pog.QueryError) {
  let decoder = {
    use changes <- decode.field(0, decode.int)
    decode.success(ChangesRow(changes:))
  }

  "SELECT changes FROM recovery.bookings WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_changes` query
/// defined in `./src/recovery/sql/put_changes.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_changes(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO recovery.bookings (id, changes) VALUES ($1, $2)
ON CONFLICT (id) DO UPDATE SET changes = excluded.changes
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
