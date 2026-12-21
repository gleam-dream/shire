//// Releases of contexts with written ports, for the tests of the release
//// fence: the files that `folio/migration` writes, with the application's own
//// statements under them, each applied in one transaction. A context installed
//// this way opens and runs without `runtime.migrate`.

import folio/migration
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import pog

pub type Refused =
  pog.TransactionError(pog.QueryError)

/// One direction of a migration file of Folio's, as statements: the isolation
/// level and the two timeouts first, then what the file does.
fn file(arguments: List(String), direction: Direction) -> List(String) {
  let assert Ok(#(_, text)) = migration.file(arguments)
  let assert Ok(#(up, down)) = string.split_once(text, "--- migration:down\n")
  let section = case direction {
    Up -> up
    Down -> down
  }
  section
  |> string.split("\n")
  |> list.filter(fn(line) { !string.starts_with(line, "--") })
  |> string.join("\n")
  |> string.split(";\n")
  |> list.filter(fn(statement) { statement != "" })
}

type Direction {
  Up
  Down
}

/// Install Folio's tables at revision 0, and the application's own. `$s`
/// stands for the schema in every statement given to this module.
pub fn install(
  db: pog.Connection,
  schema: String,
  tables: List(String),
) -> Nil {
  let assert Ok(Nil) =
    applied(db, file([schema], Up), schema, tables, fn() { Ok(Nil) })
  Nil
}

/// Move a schema to the next revision or back, with the release's other
/// changes: everything, or nothing.
pub fn apply(
  db: pog.Connection,
  schema: String,
  from: Int,
  to: Int,
  changes: List(String),
) -> Result(Nil, Refused) {
  held(db, schema, from, to, changes, fn() { Ok(Nil) })
}

/// A release whose transaction stays open while `work` runs, and rolls back
/// if it answers an error.
pub fn held(
  db: pog.Connection,
  schema: String,
  from: Int,
  to: Int,
  changes: List(String),
  work: fn() -> Result(Nil, pog.QueryError),
) -> Result(Nil, Refused) {
  let moved = case to == from + 1, from == to + 1 {
    True, _ -> file([schema, int.to_string(to)], Up)
    _, True -> file([schema, int.to_string(from)], Down)
    _, _ -> panic as "a release moves by one revision"
  }
  applied(db, moved, schema, changes, work)
}

fn applied(
  db: pog.Connection,
  file: List(String),
  schema: String,
  own: List(String),
  work: fn() -> Result(Nil, pog.QueryError),
) -> Result(Nil, Refused) {
  let own = list.map(own, string.replace(_, "$s", schema))
  use tx <- pog.transaction(db)
  use _ <- result.try(
    list.try_each(list.append(file, own), fn(statement) {
      pog.query(statement) |> pog.execute(tx)
    }),
  )
  work()
}

/// A release that must succeed.
pub fn release(
  db: pog.Connection,
  schema: String,
  from: Int,
  to: Int,
  changes: List(String),
) -> Nil {
  let assert Ok(Nil) = apply(db, schema, from, to, changes)
  Nil
}

pub fn execute(db: pog.Connection, statement: String) -> Nil {
  let assert Ok(_) = pog.query(statement) |> pog.execute(db)
  Nil
}

pub fn number(db: pog.Connection, query: String) -> Int {
  let assert Ok(pog.Returned(_, [n])) =
    pog.query(query)
    |> pog.returning(d.at([0], d.int))
    |> pog.execute(db)
  n
}

/// Wait until a session waits for a lock on a schema's relation.
pub fn blocked(db: pog.Connection, schema: String, relation: String) -> Nil {
  blocks(db, schema, relation, 400)
}

fn blocks(
  db: pog.Connection,
  schema: String,
  relation: String,
  tries: Int,
) -> Nil {
  let waiting =
    number(
      db,
      "SELECT count(*) FROM pg_locks WHERE NOT granted AND relation=to_regclass('"
        <> schema
        <> "."
        <> relation
        <> "')",
    )
  case waiting, tries {
    0, 0 -> panic as { "nothing waits for " <> schema <> "." <> relation }
    0, _ -> {
      process.sleep(5)
      blocks(db, schema, relation, tries - 1)
    }
    _, _ -> Nil
  }
}

/// Run in another process; `answer` waits for the result.
pub fn spawn(work: fn() -> a) -> process.Subject(a) {
  let reply = process.new_subject()
  process.spawn(fn() { process.send(reply, work()) })
  reply
}

pub fn answer(reply: process.Subject(a)) -> a {
  let assert Ok(answer) = process.receive(reply, 30_000)
  answer
}
