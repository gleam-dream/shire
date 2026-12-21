//// This module contains the code to run the sql queries defined in
//// `./src/adversity_deadlines/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// Runs the `add_change` query
/// defined in `./src/adversity_deadlines/sql/add_change.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn add_change(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO adversity_deadlines.changes (lease, position, version)
VALUES ($1, $2, $3)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `changes` query
/// defined in `./src/adversity_deadlines/sql/changes.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ChangesRow {
  ChangesRow(version: Int)
}

/// Runs the `changes` query
/// defined in `./src/adversity_deadlines/sql/changes.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn changes(
  db: pog.Connection,
  lease: String,
) -> Result(pog.Returned(ChangesRow), pog.QueryError) {
  let decoder = {
    use version <- decode.field(0, decode.int)
    decode.success(ChangesRow(version:))
  }

  "SELECT version FROM adversity_deadlines.changes
WHERE lease = $1 ORDER BY position
"
  |> pog.query
  |> pog.parameter(pog.text(lease))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `fired` query
/// defined in `./src/adversity_deadlines/sql/fired.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type FiredRow {
  FiredRow(version: Int, times: Int)
}

/// Every version of a lease that fired, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn fired(
  db: pog.Connection,
  lease: String,
) -> Result(pog.Returned(FiredRow), pog.QueryError) {
  let decoder = {
    use version <- decode.field(0, decode.int)
    use times <- decode.field(1, decode.int)
    decode.success(FiredRow(version:, times:))
  }

  "-- Every version of a lease that fired, for a reader outside any turn.
SELECT version, times FROM adversity_deadlines.fired
WHERE lease = $1 ORDER BY version
"
  |> pog.query
  |> pog.parameter(pog.text(lease))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_times` query
/// defined in `./src/adversity_deadlines/sql/put_times.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_times(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO adversity_deadlines.fired (lease, version, times)
VALUES ($1, $2, $3)
ON CONFLICT (lease, version) DO UPDATE SET times = excluded.times
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `times` query
/// defined in `./src/adversity_deadlines/sql/times.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type TimesRow {
  TimesRow(times: Int)
}

/// Runs the `times` query
/// defined in `./src/adversity_deadlines/sql/times.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn times(
  db: pog.Connection,
  lease: String,
  version: Int,
) -> Result(pog.Returned(TimesRow), pog.QueryError) {
  let decoder = {
    use times <- decode.field(0, decode.int)
    decode.success(TimesRow(times:))
  }

  "SELECT times FROM adversity_deadlines.fired WHERE lease = $1 AND version = $2
"
  |> pog.query
  |> pog.parameter(pog.text(lease))
  |> pog.parameter(pog.int(version))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
