//// This module contains the code to run the sql queries defined in
//// `./src/roster/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `member` query
/// defined in `./src/roster/sql/member.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type MemberRow {
  MemberRow(on_duty: Bool)
}

/// Runs the `member` query
/// defined in `./src/roster/sql/member.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn member(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(MemberRow), pog.QueryError) {
  let decoder = {
    use on_duty <- decode.field(0, decode.bool)
    decode.success(MemberRow(on_duty:))
  }

  "SELECT on_duty FROM roster.members WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `on_duty` query
/// defined in `./src/roster/sql/on_duty.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type OnDutyRow {
  OnDutyRow(people: Int)
}

/// Runs the `on_duty` query
/// defined in `./src/roster/sql/on_duty.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn on_duty(
  db: pog.Connection,
) -> Result(pog.Returned(OnDutyRow), pog.QueryError) {
  let decoder = {
    use people <- decode.field(0, decode.int)
    decode.success(OnDutyRow(people:))
  }

  "SELECT count(*) AS \"people!\" FROM roster.members WHERE on_duty
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_member` query
/// defined in `./src/roster/sql/put_member.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_member(
  db: pog.Connection,
  arg_1: String,
  arg_2: Bool,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO roster.members (id, on_duty) VALUES ($1, $2)
ON CONFLICT (id) DO UPDATE SET on_duty = excluded.on_duty
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.bool(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
