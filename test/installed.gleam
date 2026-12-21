//// Open a PostgreSQL store for the checks, installing its definition first.

import folio/context
import folio/error.{type Fault}
import folio/port
import folio/runtime
import gleam/erlang/process
import gleam/result
import pog

/// Install the definition's compatible additions, then open it.
pub fn store(
  definition: context.Definition(port.Postgres),
  pool: process.Name(pog.Message),
) -> Result(runtime.Store(port.Postgres), Fault) {
  use _ <- result.try(runtime.migrate(definition, pool))
  runtime.open(definition, pool)
}
