//// This module contains the code to run the sql queries defined in
//// `./src/boundary_faults/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// Runs the `put_steps` query
/// defined in `./src/boundary_faults/sql/put_steps.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_steps(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO boundary.progress (key, steps) VALUES ($1, $2)
ON CONFLICT (key) DO UPDATE SET steps = excluded.steps
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `steps` query
/// defined in `./src/boundary_faults/sql/steps.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type StepsRow {
  StepsRow(steps: Int)
}

/// Runs the `steps` query
/// defined in `./src/boundary_faults/sql/steps.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn steps(
  db: pog.Connection,
  key: String,
) -> Result(pog.Returned(StepsRow), pog.QueryError) {
  let decoder = {
    use steps <- decode.field(0, decode.int)
    decode.success(StepsRow(steps:))
  }

  "SELECT steps FROM boundary.progress WHERE key = $1
"
  |> pog.query
  |> pog.parameter(pog.text(key))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
