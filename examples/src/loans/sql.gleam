//// This module contains the code to run the sql queries defined in
//// `./src/loans/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import gleam/time/timestamp.{type Timestamp}
import pog

/// Runs the `add_member` query
/// defined in `./src/loans/sql/add_member.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn add_member(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO loans.members (id) VALUES ($1)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `loan` query
/// defined in `./src/loans/sql/loan.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type LoanRow {
  LoanRow(member: String, due: Timestamp, late: Bool)
}

/// Runs the `loan` query
/// defined in `./src/loans/sql/loan.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn loan(
  db: pog.Connection,
  book: String,
) -> Result(pog.Returned(LoanRow), pog.QueryError) {
  let decoder = {
    use member <- decode.field(0, decode.string)
    use due <- decode.field(1, pog.timestamp_decoder())
    use late <- decode.field(2, decode.bool)
    decode.success(LoanRow(member:, due:, late:))
  }

  "SELECT member, due, late FROM loans.loans WHERE book = $1
"
  |> pog.query
  |> pog.parameter(pog.text(book))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `member_exists` query
/// defined in `./src/loans/sql/member_exists.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type MemberExistsRow {
  MemberExistsRow(found: Bool)
}

/// Runs the `member_exists` query
/// defined in `./src/loans/sql/member_exists.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn member_exists(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(MemberExistsRow), pog.QueryError) {
  let decoder = {
    use found <- decode.field(0, decode.bool)
    decode.success(MemberExistsRow(found:))
  }

  "SELECT EXISTS (SELECT 1 FROM loans.members WHERE id = $1) AS \"found!\"
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_loan` query
/// defined in `./src/loans/sql/put_loan.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_loan(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: Timestamp,
  arg_4: Bool,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO loans.loans (book, member, due, late) VALUES ($1, $2, $3, $4)
ON CONFLICT (book) DO UPDATE
SET member = excluded.member, due = excluded.due, late = excluded.late
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.timestamp(arg_3))
  |> pog.parameter(pog.bool(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `remove_loan` query
/// defined in `./src/loans/sql/remove_loan.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn remove_loan(
  db: pog.Connection,
  book: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "DELETE FROM loans.loans WHERE book = $1
"
  |> pog.query
  |> pog.parameter(pog.text(book))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
