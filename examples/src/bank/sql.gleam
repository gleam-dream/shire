//// The bank's queries, one function each.
////
//// Handwritten, in the shape Squirrel generates: Squirrel cannot run here
//// until the gate has a database with every schema (phase B). Then each
//// query becomes a file in `src/bank/sql/` and this module is generated,
//// with the same functions and row types.

import gleam/dynamic/decode
import pog

pub type AccountExistsRow {
  AccountExistsRow(found: Bool)
}

pub fn account_exists(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(AccountExistsRow), pog.QueryError) {
  let decoder = {
    use found <- decode.field(0, decode.bool)
    decode.success(AccountExistsRow(found:))
  }
  "SELECT EXISTS (SELECT 1 FROM bank.accounts WHERE id = $1)"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

pub type AccountsRow {
  AccountsRow(id: String, balance: Int)
}

pub fn accounts(
  db: pog.Connection,
) -> Result(pog.Returned(AccountsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use balance <- decode.field(1, decode.int)
    decode.success(AccountsRow(id:, balance:))
  }
  "SELECT id, balance FROM bank.accounts"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

pub type AliasRow {
  AliasRow(account: String)
}

pub fn alias(
  db: pog.Connection,
  alias: String,
) -> Result(pog.Returned(AliasRow), pog.QueryError) {
  let decoder = {
    use account <- decode.field(0, decode.string)
    decode.success(AliasRow(account:))
  }
  "SELECT account FROM bank.aliases WHERE alias = $1"
  |> pog.query
  |> pog.parameter(pog.text(alias))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

pub type AliasesRow {
  AliasesRow(alias: String, account: String)
}

pub fn aliases(
  db: pog.Connection,
) -> Result(pog.Returned(AliasesRow), pog.QueryError) {
  let decoder = {
    use alias <- decode.field(0, decode.string)
    use account <- decode.field(1, decode.string)
    decode.success(AliasesRow(alias:, account:))
  }
  "SELECT alias, account FROM bank.aliases"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

pub type BalanceRow {
  BalanceRow(balance: Int)
}

pub fn balance(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(BalanceRow), pog.QueryError) {
  let decoder = {
    use balance <- decode.field(0, decode.int)
    decode.success(BalanceRow(balance:))
  }
  "SELECT balance FROM bank.accounts WHERE id = $1"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

pub fn put_alias(
  db: pog.Connection,
  alias: String,
  account: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  "INSERT INTO bank.aliases (alias, account) VALUES ($1, $2)"
  |> pog.query
  |> pog.parameter(pog.text(alias))
  |> pog.parameter(pog.text(account))
  |> pog.execute(db)
}

pub fn put_balance(
  db: pog.Connection,
  id: String,
  balance: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  "INSERT INTO bank.accounts (id, balance) VALUES ($1, $2)
   ON CONFLICT (id) DO UPDATE SET balance = excluded.balance"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.int(balance))
  |> pog.execute(db)
}
