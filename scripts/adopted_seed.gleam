//// Seeds an installation of the last release before Folio wrote migration
//// files. `scripts/migrations` copies this module into the tree of that
//// pinned commit and runs it there, on that commit's own `test/alarm.gleam`.

import alarm
import folio/runtime
import gleam/io
import gleam/list
import installed
import postgres_check
import timing

pub fn main() -> Nil {
  let pool = postgres_check.connect()
  let assert Ok(app) = alarm.new("alarms")
  let assert Ok(s) = installed.store(app.definition, pool)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(s, "quiet", app.set, "quiet")
  let assert [ring] = timing.ready(s, 1, 2)
  let assert Ok(#(_, runtime.Recorded("ring", runtime.Refused(_)))) =
    runtime.deliver(s, ring)
  // Two deadlines stay pending.
  list.each(["loud", "late"], fn(id) {
    let assert Ok(#(_, runtime.Accepted(Nil))) =
      runtime.submit(s, id, app.set, id)
  })
  io.println("125af44 recorded turns and a refusal, and left two deadlines")
}
