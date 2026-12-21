//// Runs in `scripts/migrations` once the installation that release 125af44
//// made is adopted: this engine opens it without `runtime.migrate`, answers
//// an old ID with its old outcome and delivers an old deadline.

import alarm
import folio/error
import folio/runtime
import gleam/io
import postgres_check

pub fn main() -> Nil {
  let pool = postgres_check.connect()
  let assert Ok(app) = alarm.new("alarms")
  let assert Ok([]) = runtime.unreadable(app.definition, pool)
  let assert Ok(s) = runtime.open(app.definition, pool)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(s, "loud", app.set, "loud")
  let assert Error(error.ReusedId) = runtime.submit(s, "loud", app.set, "late")
  let assert Ok(runtime.Backlog(pending: 1, ..)) = runtime.backlog(s)
  let assert Ok([ring]) = runtime.ready(s, 10)
  let assert Ok(#(_, runtime.Recorded("ring", runtime.Accepted(_)))) =
    runtime.deliver(s, ring)
  io.println("This engine opened and served an adopted installation of 125af44")
}
