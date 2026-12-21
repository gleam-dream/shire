//// Runs beside `layout_seed.gleam` once `test/adoption.gleam` has adopted
//// the schema: the older engine neither opens nor migrates it.

import alarm
import folio/error
import folio/runtime
import gleam/io
import postgres_check

pub fn main() -> Nil {
  let pool = postgres_check.connect()
  let assert Ok(app) = alarm.new("layout")
  let assert Error(error.SchemaChanged) = runtime.open(app.definition, pool)
  let assert Error(error.SchemaChanged) = runtime.migrate(app.definition, pool)
  io.println("Previous engine refused the upgraded layout")
}
