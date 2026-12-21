//// Runs beside `adopted_seed.gleam` while its installation is adopted: that
//// release neither opens nor migrates it.

import alarm
import folio/error
import folio/runtime
import gleam/io
import postgres_check

pub fn main() -> Nil {
  let pool = postgres_check.connect()
  let assert Ok(app) = alarm.new("alarms")
  let assert Error(error.SchemaChanged) = runtime.open(app.definition, pool)
  let assert Error(error.SchemaChanged) = runtime.migrate(app.definition, pool)
  io.println("125af44 refused the adopted installation")
}
