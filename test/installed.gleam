//// PostgreSQL for the checks: a pool on the disposable cluster, and a
//// context's tables as its migration files make them.
////
//// Folio's own package has no Cigogne. The checks apply the text that
//// `folio/migration` writes themselves, as Cigogne does: one statement at a
//// time, in one transaction. `scripts/migrations` runs the files through the
//// real tool.

import folio/context
import folio/migration
import folio/port
import folio/runtime
import folio/telemetry
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/otp/actor
import gleam/string
import pog

@external(erlang, "folio_test_ffi", "socket")
fn socket() -> String

pub fn connect(
  database: String,
  configure: fn(pog.Config) -> pog.Config,
) -> process.Name(pog.Message) {
  connect_at("", database, configure)
}

/// The same, by the socket in this folder of the cluster's.
pub fn connect_at(
  folder: String,
  database: String,
  configure: fn(pog.Config) -> pog.Config,
) -> process.Name(pog.Message) {
  let assert True = socket() != ""
  let name = process.new_name("folio_tests")
  let config =
    pog.default_config(name)
    |> pog.host(socket() <> folder)
    |> pog.user("folio_test")
    |> pog.database(database)
    |> pog.port(5432)
    |> configure
  let assert Ok(actor.Started(_, _)) = pog.start(config)
  name
}

/// A new installation at `revision`, whose last release made `tables`.
pub fn new(
  pool: process.Name(pog.Message),
  context: String,
  revision: Int,
  tables: List(String),
) -> Nil {
  first(pool, context)
  upgrade(pool, context)
  int.range(from: 1, to: revision, with: Nil, run: fn(_, n) {
    release(pool, context, n, [])
  })
  release(pool, context, revision, tables)
}

/// The tables as engine 4 had them.
pub fn first(pool: process.Name(pog.Message), context: String) -> Nil {
  up(pool, [context], [])
}

/// Their upgrade to this engine.
pub fn upgrade(pool: process.Name(pog.Message), context: String) -> Nil {
  up(pool, [context, "upgrade"], [])
}

/// The release to `revision`, with these statements of the application.
pub fn release(
  pool: process.Name(pog.Message),
  context: String,
  revision: Int,
  changes: List(String),
) -> Nil {
  up(pool, [context, int.to_string(revision)], changes)
}

/// Take over an installation of an older Folio, in place.
pub fn adopt(pool: process.Name(pog.Message), context: String) -> Nil {
  up(pool, [context, "adopt"], [])
  upgrade(pool, context)
}

fn up(
  pool: process.Name(pog.Message),
  step: List(String),
  changes: List(String),
) -> Nil {
  let assert Ok(#(name, text)) = migration.file(step)
  let assert Ok(#(up, _)) = string.split_once(text, "--- migration:down")
  let statements =
    string.split(up, "\n")
    |> list.filter(fn(line) { !string.starts_with(line, "--") })
    |> string.join("\n")
    |> string.split(";\n")
    |> list.filter(fn(statement) { string.trim(statement) != "" })
    |> list.append(changes)
  let assert Ok(Nil) =
    pog.transaction(pog.named_connection(pool), fn(db) {
      use statement <- list.try_each(statements)
      pog.query(statement) |> pog.execute(db)
    })
    as name
  Nil
}

pub fn open(
  definition: context.Definition(port.Postgres),
  pool: process.Name(pog.Message),
) -> runtime.Store(port.Postgres) {
  let assert Ok(store) = runtime.open(definition, pool)
  store
}

pub fn execute(pool: process.Name(pog.Message), sql: String) -> Nil {
  let assert Ok(_) = pog.query(sql) |> pog.execute(pog.named_connection(pool))
    as sql
  Nil
}

/// Make a database: a name, and what it is a copy of. The server copies and syncs
/// a few hundred files for it, which a busy machine has not always done in the
/// five seconds that the driver gives a query. Only this has longer: another
/// statement of a check that waits so long waits for a lock.
pub fn create(admin: process.Name(pog.Message), database: String) -> Nil {
  let assert Ok(_) =
    pog.query("CREATE DATABASE " <> database)
    |> pog.timeout(60_000)
    |> pog.execute(pog.named_connection(admin))
    as database
  Nil
}

/// The one number this query gives.
pub fn number(pool: process.Name(pog.Message), sql: String) -> Int {
  let assert Ok(pog.Returned(_, [n])) =
    pog.query(sql)
    |> pog.returning(d.at([0], d.int))
    |> pog.execute(pog.named_connection(pool))
    as sql
  n
}

/// The same store with an observer of its own, linked to the caller.
pub fn observed(
  store: runtime.Store(port.Postgres),
  handle: fn(telemetry.Event) -> Nil,
) -> runtime.Store(port.Postgres) {
  let name = process.new_name("observer")
  let assert Ok(_) = telemetry.observer(name, handle).start()
  runtime.observed(store, by: name)
}
