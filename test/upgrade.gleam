import folio
import folio/data
import folio/error
import folio/runtime
import gleam/io
import gleam/option
import postgres_check
import previous

pub fn main() {
  let pool = postgres_check.connect()
  let #(p, ep, sums) = previous.definition()
  let assert Error(error.SchemaChanged) = runtime.open(p, pool)
  let assert Ok(_) = runtime.migrate(p, pool)
  let assert Ok(db) = runtime.open(p, pool)
  let assert Ok(#(_, folio.Accepted(1))) =
    runtime.submit(db, "start", 9, ep, #("x", 2))
  let assert Ok(#(_, folio.Refused("negative"))) =
    runtime.submit(db, "negative", 9, ep, #("x", -1))
  let assert Ok(folio.Reproduced) = folio.replay(db, "start")
  let assert Ok(folio.Reproduced) = folio.replay(db, "negative")
  let assert Ok([old]) = runtime.ready(db, 10, 2)
  let assert Ok(_) = runtime.deliver(db, old, 10)
  let assert Ok(_) = runtime.deliver(db, old, 10)
  let assert Ok([fresh]) = runtime.ready(db, 11, 2)
  let assert Ok(_) = runtime.deliver(db, fresh, 11)
  let assert Ok(option.Some(3)) = runtime.inspect(db, data.reader(sums)("x"))
  let assert Ok(option.Some(1_000_000)) =
    runtime.inspect(db, data.reader(sums)("load1000000"))
  let assert Ok(1_000_001) = runtime.inspect(db, data.count(sums))
  let assert Error(error.ReadLimit("totals", 20)) =
    runtime.inspect(db, data.at_most(sums, 20))
  let assert Ok([]) = runtime.ready(db, 12, 1)
  io.println(
    "Crash recovery and baseline migration retained both outcomes and resumed the timer on a million-row table",
  )
}
