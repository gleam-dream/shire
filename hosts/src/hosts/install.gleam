//// The databases of the scenarios, and the releases of `hosts/desk` on them.
//// The statements are those of the files that `folio/migration` writes.

import folio/migration
import gleam/erlang/process
import gleam/list
import gleam/result
import gleam/string
import hosts/database
import hosts/desk
import pog

/// A new database with the first release and the receiver's tables, and a pool
/// to it.
pub fn fresh(admin: pog.Connection, name: String) -> process.Name(pog.Message) {
  execute(admin, "CREATE DATABASE " <> name)
  let pool = database.pool(name, 2)
  let db = pog.named_connection(pool)
  apply(db, ["desk"], [])
  apply(db, ["desk", "1"], desk.tables)
  list.each(desk.outside, execute(db, _))
  pool
}

/// One file of Folio's, and the application's statements under it, in one
/// transaction. It must succeed.
pub fn apply(db: pog.Connection, file: List(String), own: List(String)) -> Nil {
  let assert Ok(Nil) = tried(db, file, own)
  Nil
}

/// Or why it did not.
pub fn tried(
  db: pog.Connection,
  file: List(String),
  own: List(String),
) -> Result(Nil, pog.TransactionError(pog.QueryError)) {
  let assert Ok(#(_, text)) = migration.file(file)
  let assert Ok(#(up, _)) = string.split_once(text, "--- migration:down\n")
  let statements =
    string.split(up, "\n")
    |> list.filter(fn(line) { !string.starts_with(line, "--") })
    |> string.join("\n")
    |> string.split(";\n")
    |> list.filter(fn(statement) { statement != "" })
  use tx <- pog.transaction(db)
  use statement <- list.try_each(list.append(statements, own))
  pog.query(statement) |> pog.execute(tx) |> result.replace(Nil)
}

pub fn execute(db: pog.Connection, statement: String) -> Nil {
  let assert Ok(_) = pog.query(statement) |> pog.execute(db) as statement
  Nil
}
