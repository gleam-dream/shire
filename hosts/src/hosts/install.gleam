//// The databases of the scenarios, and the releases of `hosts/desk` on them.
//// The statements are those of the files that `folio/migration` writes.

import folio/migration
import gleam/list
import gleam/result
import gleam/string
import hosts/database.{First, Second}
import hosts/desk
import pog

/// The databases of one run: the context's, and what is on the second server.
pub type Place {
  Place(name: String, db: pog.Connection, other: pog.Connection)
}

/// A new database of this name on each server, still empty.
pub fn places(name: String) -> Place {
  list.each([First, Second], fn(server) {
    let admin = pog.named_connection(database.pool(server, "postgres", 1))
    execute(admin, "CREATE DATABASE " <> name)
  })
  Place(
    name:,
    db: pog.named_connection(database.pool(First, name, 2)),
    other: pog.named_connection(database.pool(Second, name, 2)),
  )
}

/// The same databases, once another server has the first one's place.
pub fn again(at: Place) -> Place {
  Place(..at, db: pog.named_connection(database.pool(First, at.name, 2)))
}

/// With the first release of the desk, and its receiver's tables on the second
/// server.
pub fn desk(name: String) -> Place {
  let at = places(name)
  context(at.db, "desk", desk.tables)
  list.each(desk.outside, execute(at.other, _))
  list.each(desk.plain_tables, execute(at.db, _))
  at
}

/// A context at its first release.
pub fn context(
  db: pog.Connection,
  schema: String,
  tables: List(String),
) -> Nil {
  apply(db, [schema], [])
  apply(db, [schema, "upgrade"], [])
  apply(db, [schema, "1"], tables)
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
