import folio/data
import folio/error
import folio/runtime
import gleam/io
import gleam/option
import postgres_check
import previous
import timing

pub fn main() {
  let pool = postgres_check.connect()
  let #(p, ep, sums) = previous.definition()
  let assert Error(error.SchemaChanged) = runtime.open(p, pool)
  let assert Ok(_) = runtime.migrate(p, pool)
  let assert Ok(db) = runtime.open(p, pool)
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(db, "start", ep, #("x", 2))
  let assert Ok(#(_, runtime.Refused("negative"))) =
    runtime.submit(db, "negative", ep, #("x", -1))
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "start")
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "negative")
  // The baseline armed its timer at its caller's time 6: long due by the
  // database clock. Its successor is armed one millisecond after this turn.
  let assert Ok([old]) = runtime.ready(db, 2)
  let assert Ok(_) = runtime.deliver(db, old)
  let assert Ok(_) = runtime.deliver(db, old)
  let assert [fresh] = timing.ready(db, 1, 2)
  let assert Ok(_) = runtime.deliver(db, fresh)
  let assert Ok(option.Some(3)) = runtime.inspect(db, data.reader(sums)("x"))
  let assert Ok(option.Some(1_000_000)) =
    runtime.inspect(db, data.reader(sums)("load1000000"))
  let assert Ok(1_000_001) = runtime.inspect(db, data.count(sums))
  let assert Error(error.ReadLimit("totals", 20)) =
    runtime.inspect(db, data.at_most(sums, 20))
  let assert Ok([]) = runtime.ready(db, 1)
  io.println(
    "Crash recovery and baseline migration retained both outcomes and resumed the timer on a million-row table",
  )
  refused_before_kept(pool)
}

/// A broken reference the baseline recorded, before refused proposals were
/// kept: it audits and deduplicates as before, and replay cannot verify it.
fn refused_before_kept(pool) -> Nil {
  let #(p, assign) = previous.linked()
  let assert Ok(_) = runtime.migrate(p, pool)
  let assert Ok(db) = runtime.open(p, pool)
  let assert Ok(option.Some(audit)) = runtime.audit(db, "early")
  let assert runtime.Audit(
    runtime.Recorded("assign", runtime.ReferenceViolation("aliases")),
    _,
    _,
    5,
    trace,
  ) = audit
  let assert True = trace == previous.broken_reference_trace as trace
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(db, "early")
  let assert Ok(#(_, runtime.ReferenceViolation("aliases"))) =
    runtime.submit(db, "early", assign, #("x", "ghost"))
  let assert Error(error.ReusedId) =
    runtime.submit(db, "early", assign, #("x", "other"))
  // The same refusal recorded now keeps its proposal and reproduces.
  let assert Ok(#(_, runtime.ReferenceViolation("aliases"))) =
    runtime.submit(db, "late", assign, #("y", "ghost"))
  let assert Ok(runtime.ReferenceViolated("aliases")) =
    runtime.replay(db, "late")
  io.println(
    "A broken reference the baseline recorded audited and deduplicated as before and replayed as insufficient evidence",
  )
}
