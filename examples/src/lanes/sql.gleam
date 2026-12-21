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
