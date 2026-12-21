//// Open a PostgreSQL store for the examples, installing its definition
//// first: the deployment step and the application start in one call.

import folio/context
import folio/error.{type Fault}
import folio/port
import folio/runtime
import gleam/erlang/process
import gleam/list
import gleam/result
import gleam/string
import pog

/// Install the definition's compatible additions, then open it.
pub fn store(
  definition: context.Definition(port.Postgres),
  pool: process.Name(pog.Message),
) -> Result(runtime.Store(port.Postgres), Fault) {
  use _ <- result.try(runtime.migrate(definition, pool))
  runtime.open(definition, pool)
}

@external(erlang, "check_ffi", "file")
fn file(path: String) -> String

/// Create an application's own tables from a plain SQL file, after `store`
/// has made their schema. Temporary: a migration file does this from phase B
/// on.
pub fn tables(pool: process.Name(pog.Message), path: String) -> Nil {
  let statements =
    string.split(file(path), ";")
    |> list.filter(fn(statement) { string.trim(statement) != "" })
  let assert Ok(Nil) =
    pog.transaction(pog.named_connection(pool), fn(tx) {
      list.try_each(statements, fn(statement) {
        pog.query(statement) |> pog.execute(tx) |> result.replace(Nil)
      })
    })
  Nil
}
