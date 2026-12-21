//// Seeds the layout before claims named their turn, for the upgrade
//// qualification. `scripts/check` copies this into the tree of that pinned
//// commit and runs it there, on that commit's own `test/alarm.gleam`.

import alarm
import folio/runtime
import gleam/io
import installed
import postgres_check

pub fn main() -> Nil {
  let pool = postgres_check.connect()
  let assert Ok(app) = alarm.new("layout")
  let assert Ok(s) = installed.store(app.definition, pool)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(s, "loud", app.set, "loud")
  io.println("Previous layout recorded a turn and armed a deadline")
}
