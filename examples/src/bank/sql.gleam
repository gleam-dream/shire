//// This module contains the code to run the sql queries defined in
//// `./src/bank/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `account_exists` query
/// defined in `./src/bank/sql/account_exists.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AccountExistsRow {
  AccountExistsRow(found: Bool)
}

/// Runs the `account_exists` query
/// defined in `./src/bank/sql/account_exists.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn account_exists(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(AccountExistsRow), pog.QueryError) {
  let decoder = {
    use found <- decode.field(0, decode.bool)
    decode.success(AccountExistsRow(found:))
  }

  "SELECT EXISTS (SELECT 1 FROM bank.accounts WHERE id = $1) AS \"found!\"
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `accounts` query
/// defined in `./src/bank/sql/accounts.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AccountsRow {
  AccountsRow(id: String, balance: Int)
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
    use balance <- decode.field(1, decode.int)
    decode.success(AccountsRow(id:, balance:))
  }

  "-- Every account, for a reader outside any turn.
SELECT id, balance FROM bank.accounts
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `alias` query
/// defined in `./src/bank/sql/alias.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AliasRow {
  AliasRow(account: String)
}

/// Runs the `alias` query
/// defined in `./src/bank/sql/alias.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn alias(
  db: pog.Connection,
  alias: String,
) -> Result(pog.Returned(AliasRow), pog.QueryError) {
  let decoder = {
    use account <- decode.field(0, decode.string)
    decode.success(AliasRow(account:))
  }

  "SELECT account FROM bank.aliases WHERE alias = $1
"
  |> pog.query
  |> pog.parameter(pog.text(alias))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `aliases` query
/// defined in `./src/bank/sql/aliases.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AliasesRow {
  AliasesRow(alias: String, account: String)
}

/// Every alias, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn aliases(
  db: pog.Connection,
) -> Result(pog.Returned(AliasesRow), pog.QueryError) {
  let decoder = {
    use alias <- decode.field(0, decode.string)
    use account <- decode.field(1, decode.string)
    decode.success(AliasesRow(alias:, account:))
  }

  "-- Every alias, for a reader outside any turn.
SELECT alias, account FROM bank.aliases
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `balance` query
/// defined in `./src/bank/sql/balance.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type BalanceRow {
  BalanceRow(balance: Int)
}

/// Runs the `balance` query
/// defined in `./src/bank/sql/balance.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn balance(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(BalanceRow), pog.QueryError) {
  let decoder = {
    use balance <- decode.field(0, decode.int)
    decode.success(BalanceRow(balance:))
  }

  "SELECT balance FROM bank.accounts WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_alias` query
/// defined in `./src/bank/sql/put_alias.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_alias(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO bank.aliases (alias, account) VALUES ($1, $2)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_balance` query
/// defined in `./src/bank/sql/put_balance.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_balance(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO bank.accounts (id, balance) VALUES ($1, $2)
ON CONFLICT (id) DO UPDATE SET balance = excluded.balance
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
