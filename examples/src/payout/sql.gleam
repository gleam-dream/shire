//// This module contains the code to run the sql queries defined in
//// `./src/payout/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `award` query
/// defined in `./src/payout/sql/award.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AwardRow {
  AwardRow(account: String, amount: Int)
}

/// Runs the `award` query
/// defined in `./src/payout/sql/award.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn award(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(AwardRow), pog.QueryError) {
  let decoder = {
    use account <- decode.field(0, decode.string)
    use amount <- decode.field(1, decode.int)
    decode.success(AwardRow(account:, amount:))
  }

  "SELECT account, amount FROM awards.awards WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `grant_award` query
/// defined in `./src/payout/sql/grant_award.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn grant_award(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO awards.awards (id, account, amount) VALUES ($1, $2, $3)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `settle` query
/// defined in `./src/payout/sql/settle.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn settle(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO awards.settlements (award) VALUES ($1)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `settlement` query
/// defined in `./src/payout/sql/settlement.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type SettlementRow {
  SettlementRow(awarded: Bool, settled: Bool)
}

/// Runs the `settlement` query
/// defined in `./src/payout/sql/settlement.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn settlement(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(SettlementRow), pog.QueryError) {
  let decoder = {
    use awarded <- decode.field(0, decode.bool)
    use settled <- decode.field(1, decode.bool)
    decode.success(SettlementRow(awarded:, settled:))
  }

  "SELECT
  EXISTS (SELECT 1 FROM awards.awards WHERE id = $1) AS \"awarded!\",
  EXISTS (SELECT 1 FROM awards.settlements WHERE award = $1) AS \"settled!\"
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `settlements` query
/// defined in `./src/payout/sql/settlements.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type SettlementsRow {
  SettlementsRow(award: String)
}

/// Every settled award, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn settlements(
  db: pog.Connection,
) -> Result(pog.Returned(SettlementsRow), pog.QueryError) {
  let decoder = {
    use award <- decode.field(0, decode.string)
    decode.success(SettlementsRow(award:))
  }

  "-- Every settled award, for a reader outside any turn.
SELECT award FROM awards.settlements
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}
