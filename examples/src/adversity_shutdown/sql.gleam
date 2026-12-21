//// This module contains the code to run the sql queries defined in
//// `./src/adversity_shutdown/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// Runs the `grant` query
/// defined in `./src/adversity_shutdown/sql/grant.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn grant(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO adversity_shutdown.grants (subscriber) VALUES ($1)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `granted` query
/// defined in `./src/adversity_shutdown/sql/granted.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GrantedRow {
  GrantedRow(found: Bool)
}

/// Runs the `granted` query
/// defined in `./src/adversity_shutdown/sql/granted.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn granted(
  db: pog.Connection,
  subscriber: String,
) -> Result(pog.Returned(GrantedRow), pog.QueryError) {
  let decoder = {
    use found <- decode.field(0, decode.bool)
    decode.success(GrantedRow(found:))
  }

  "SELECT EXISTS (
  SELECT 1 FROM adversity_shutdown.grants WHERE subscriber = $1
) AS \"found!\"
"
  |> pog.query
  |> pog.parameter(pog.text(subscriber))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
