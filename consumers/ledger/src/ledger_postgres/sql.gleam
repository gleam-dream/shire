//// This module contains the code to run the sql queries defined in
//// `./src/ledger_postgres/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// Years of paid invoices of 100, written straight into the table: $2 of them.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn add_history(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Years of paid invoices of 100, written straight into the table: $2 of them.
INSERT INTO ledger.invoices
  (account_id, id, amount_cents, paid_cents, due_at, status, stage)
SELECT $1, 'old-' || n, 100, 100, 0, 'paid', 'current'
FROM generate_series(1, $2::integer) AS n
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `miscounted` query
/// defined in `./src/ledger_postgres/sql/miscounted.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type MiscountedRow {
  MiscountedRow(id: String)
}

/// Every account whose total differs from what its invoices say.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn miscounted(
  db: pog.Connection,
) -> Result(pog.Returned(MiscountedRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(MiscountedRow(id:))
  }

  "-- Every account whose total differs from what its invoices say.
SELECT id
FROM ledger.accounts
WHERE open_cents <> (
  SELECT coalesce(sum(amount_cents - paid_cents), 0)
  FROM ledger.invoices
  WHERE account_id = accounts.id AND status = 'open')
ORDER BY id
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Receipts that sort between '<account>-early' and '<account>-late': $2 of
/// them, so that those two message IDs are on different pages of the journal's
/// index. Folio stores the ID of a submission behind the prefix 'input:'.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn spread_journal(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Receipts that sort between '<account>-early' and '<account>-late': $2 of
-- them, so that those two message IDs are on different pages of the journal's
-- index. Folio stores the ID of a submission behind the prefix 'input:'.
INSERT INTO ledger.folio_journal
  (id, owner, machine, command, moment, result, detail, trace)
SELECT 'input:' || $1::text || '-k' || n, '', '', '', 0, 'ok', '', 'null'
FROM generate_series(1, $2::integer) AS n
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
