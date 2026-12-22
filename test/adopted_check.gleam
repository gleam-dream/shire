//// Runs in `scripts/migrations`, and in `adoption` over a million turns, once
//// the installation that release 125af44 made is adopted: this engine reads
//// its pending work, a release copies its text tables into the application's
//// own, and then an old ID answers with its old outcome and an old deadline is
//// delivered.

import alarm
import folio/error
import folio/runtime.{Accepted}
import gleam/erlang/process
import gleam/io
import installed
import pog

pub fn main() -> Nil {
  run(installed.connect("postgres", pog.pool_size(_, 4)))
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = alarm.new("alarms", alarm.postgres("alarms"))
  let assert Ok(runtime.Comparison([runtime.Revision(0)], 0)) =
    runtime.compare(app.definition, pool, turns: 1000)
  let assert Error(error.SchemaChanged) = runtime.open(app.definition, pool)
  installed.release(pool, "alarms", 1, alarm.release("alarms"))
  let s = runtime.checked(installed.open(app.definition, pool))
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(s, "loud", app.set, "loud")
  let assert Error(error.ReusedId) = runtime.submit(s, "loud", app.set, "late")
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "loud")
  let assert Ok(runtime.Backlog(pending: 1, ..)) = runtime.backlog(s)
  let assert Ok([ring]) = runtime.ready(s, 10)
  let assert Ok(#(_, runtime.Recorded("ring", Accepted("1")))) =
    runtime.deliver(s, ring)
  // The old engine rang `loud`, and this one `late`.
  let assert 2 =
    installed.number(
      pool,
      "SELECT count(*) FROM alarms.counts WHERE id IN ('loud', 'late') AND rings = 1",
    )
  let assert 3 = installed.number(pool, "SELECT count(*) FROM alarms.alarms")
  io.println("This engine opened and served an adopted installation of 125af44")
}
