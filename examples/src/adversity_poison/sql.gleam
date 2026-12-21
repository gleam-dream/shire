//// This module contains the code to run the sql queries defined in
//// `./src/adversity_poison/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `account` query
/// defined in `./src/adversity_poison/sql/account.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AccountRow {
  AccountRow(status: Status, total: Int)
}

/// Runs the `account` query
/// defined in `./src/adversity_poison/sql/account.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn account(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(AccountRow), pog.QueryError) {
  let decoder = {
    use status <- decode.field(0, status_decoder())
    use total <- decode.field(1, decode.int)
    decode.success(AccountRow(status:, total:))
  }

  "SELECT status, total FROM adv_poison.accounts WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `accounts` query
/// defined in `./src/adversity_poison/sql/accounts.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AccountsRow {
  AccountsRow(id: String, status: Status, total: Int)
}

/// Every account, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn accounts(
  db: pog.Connection,
) -> Result(pog.Returned(AccountsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use status <- decode.field(1, status_decoder())
    use total <- decode.field(2, decode.int)
    decode.success(AccountsRow(id:, status:, total:))
  }

  "-- Every account, for a reader outside any turn.
SELECT id, status, total FROM adv_poison.accounts
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_account` query
/// defined in `./src/adversity_poison/sql/put_account.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_account(
  db: pog.Connection,
  arg_1: String,
  arg_2: Status,
  arg_3: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO adv_poison.accounts (id, status, total) VALUES ($1, $2, $3)
ON CONFLICT (id) DO UPDATE SET status = excluded.status, total = excluded.total
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(status_encoder(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

// --- Enums -------------------------------------------------------------------

/// Corresponds to the Postgres `status` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type Status {
  Frozen
  Open
}

fn status_decoder() -> decode.Decoder(Status) {
  use status <- decode.then(decode.string)
  case status {
    "frozen" -> decode.success(Frozen)
    "open" -> decode.success(Open)
    _ -> decode.failure(Frozen, "Status")
  }
}

fn status_encoder(status) -> pog.Value {
  case status {
    Frozen -> "frozen"
    Open -> "open"
  }
  |> pog.text
}
