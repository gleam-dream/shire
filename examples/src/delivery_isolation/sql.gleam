//// This module contains the code to run the sql queries defined in
//// `./src/delivery_isolation/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `bumps` query
/// defined in `./src/delivery_isolation/sql/bumps.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type BumpsRow {
  BumpsRow(bumps: Int)
}

/// Runs the `bumps` query
/// defined in `./src/delivery_isolation/sql/bumps.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn bumps(
  db: pog.Connection,
  key: String,
) -> Result(pog.Returned(BumpsRow), pog.QueryError) {
  let decoder = {
    use bumps <- decode.field(0, decode.int)
    decode.success(BumpsRow(bumps:))
  }

  "SELECT bumps FROM iso_raise.counters WHERE key = $1
"
  |> pog.query
  |> pog.parameter(pog.text(key))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_bumps` query
/// defined in `./src/delivery_isolation/sql/put_bumps.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_bumps(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO iso_raise.counters (key, bumps) VALUES ($1, $2)
ON CONFLICT (key) DO UPDATE SET bumps = excluded.bumps
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
