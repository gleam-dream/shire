//// A table declared on a dropped builder, on PostgreSQL: the migration
//// never creates it, and a turn that reads it is refused before anything is
//// recorded, as on the memory store (`declared_test.dropped_declaration_test`).

import folio/data
import folio/error
import folio/runtime
import gleam/erlang/process
import gleam/io
import gleam/option
import mapped/declared_test
import mapped/installed
import pog

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  let #(definition, count, kept, dropped) =
    declared_test.dropped_table("dropping")
  let assert Ok(store) = installed.store(definition, pool)
  let assert Error(error.Mismatch("dropped")) =
    runtime.submit(store, "one", count, "x")
  let assert Ok(option.None) = runtime.audit(store, "one")
  let assert Error(error.Mismatch("dropped")) =
    runtime.inspect(store, data.get(dropped, "x"))
  let assert Ok(option.None) = runtime.inspect(store, data.reader(kept)("x"))
  io.println(
    "A table whose declaring builder was dropped was refused with Mismatch on PostgreSQL",
  )
}
