//// Runs beside `adopted_seed.gleam` after the adoption's down: that release
//// opens its installation, answers an old ID and delivers an old deadline.

import alarm
import folio/runtime
import gleam/io
import postgres_check

pub fn main() -> Nil {
  let pool = postgres_check.connect()
  let assert Ok(app) = alarm.new("alarms")
  let assert Ok(s) = runtime.open(app.definition, pool)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(s, "loud", app.set, "loud")
  let assert Ok(runtime.Backlog(pending: 2, ..)) = runtime.backlog(s)
  let assert Ok([ring, _]) = runtime.ready(s, 10)
  let assert Ok(#(_, runtime.Recorded("ring", runtime.Accepted("1")))) =
    runtime.deliver(s, ring)
  io.println("125af44 opened and served its installation after the down")
}
