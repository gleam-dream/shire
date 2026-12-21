//// This module contains the code to run the sql queries defined in
//// `./src/adversity_capacity/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `count_taken` query
/// defined in `./src/adversity_capacity/sql/count_taken.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CountTakenRow {
  CountTakenRow(taken: Int)
}

/// Runs the `count_taken` query
/// defined in `./src/adversity_capacity/sql/count_taken.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn count_taken(
  db: pog.Connection,
  event: String,
) -> Result(pog.Returned(CountTakenRow), pog.QueryError) {
  let decoder = {
    use taken <- decode.field(0, decode.int)
    decode.success(CountTakenRow(taken:))
  }

  "SELECT count(*) AS \"taken!\" FROM seats.taken WHERE event = $1
"
  |> pog.query
  |> pog.parameter(pog.text(event))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `place` query
/// defined in `./src/adversity_capacity/sql/place.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type PlaceRow {
  PlaceRow(place: Int)
}

/// Runs the `place` query
/// defined in `./src/adversity_capacity/sql/place.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn place(
  db: pog.Connection,
  event: String,
  guest: String,
) -> Result(pog.Returned(PlaceRow), pog.QueryError) {
  let decoder = {
    use place <- decode.field(0, decode.int)
    decode.success(PlaceRow(place:))
  }

  "SELECT place FROM seats.taken WHERE event = $1 AND guest = $2
"
  |> pog.query
  |> pog.parameter(pog.text(event))
  |> pog.parameter(pog.text(guest))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `take` query
/// defined in `./src/adversity_capacity/sql/take.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn take(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO seats.taken (event, guest, place) VALUES ($1, $2, $3)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
