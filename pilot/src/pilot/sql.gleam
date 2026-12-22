//// This module contains the code to run the sql queries defined in
//// `./src/pilot/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `find_case` query
/// defined in `./src/pilot/sql/find_case.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type FindCaseRow {
  FindCaseRow(status: String, revision: Int, due_ms: Int)
}

/// A case, if it was opened.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn find_case(
  db: pog.Connection,
  case_id: String,
) -> Result(pog.Returned(FindCaseRow), pog.QueryError) {
  let decoder = {
    use status <- decode.field(0, decode.string)
    use revision <- decode.field(1, decode.int)
    use due_ms <- decode.field(2, decode.int)
    decode.success(FindCaseRow(status:, revision:, due_ms:))
  }

  "-- A case, if it was opened.
SELECT status, revision, due_ms FROM casedesk.cases WHERE case_id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(case_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Open a case, or replace what it holds.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_case(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: Int,
  arg_4: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Open a case, or replace what it holds.
INSERT INTO casedesk.cases (case_id, status, revision, due_ms) VALUES ($1, $2, $3, $4)
ON CONFLICT (case_id) DO UPDATE
SET status = excluded.status, revision = excluded.revision, due_ms = excluded.due_ms
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Remove a resolved case. No later command changes one.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn remove_case(
  db: pog.Connection,
  case_id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Remove a resolved case. No later command changes one.
DELETE FROM casedesk.cases WHERE case_id = $1 AND status = 'resolved'
"
  |> pog.query
  |> pog.parameter(pog.text(case_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
