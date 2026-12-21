//// This module contains the code to run the sql queries defined in
//// `./src/handoff/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// Runs the `give` query
/// defined in `./src/handoff/sql/give.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn give(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO award_source.given (recipient) VALUES ($1)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `given` query
/// defined in `./src/handoff/sql/given.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GivenRow {
  GivenRow(given: Bool)
}

/// Runs the `given` query
/// defined in `./src/handoff/sql/given.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn given(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(GivenRow), pog.QueryError) {
  let decoder = {
    use given <- decode.field(0, decode.bool)
    decode.success(GivenRow(given:))
  }

  "SELECT EXISTS (SELECT 1 FROM award_source.given WHERE recipient = $1) AS \"given!\"
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
