//// Seeds the baseline for the upgrade qualification. `scripts/check` runs
//// it with the pinned pre-production commit only, beside
//// `scripts/previous.gleam`: both call that engine's API, where the caller
//// supplied each turn's time and the `folio` module was public, so this
//// release does not compile them.

import folio
import gleam/io
import postgres_check
import previous

pub fn main() {
  let pool = postgres_check.connect()
  let #(p, ep, _) = previous.definition()
  let assert Ok(db) = folio.postgres(p, pool)
  let assert Ok(#(_, folio.Accepted(1))) =
    folio.submit(db, "start", 5, ep, #("x", 2))
  let assert Ok(#(_, folio.Refused("negative"))) =
    folio.submit(db, "negative", 5, ep, #("x", -1))
  let assert Ok([_]) = folio.ready(db, 6, 1)
  let #(links, assign) = previous.linked()
  let assert Ok(links) = folio.postgres(links, pool)
  let assert Ok(#(_, folio.ReferenceViolation("aliases"))) =
    folio.submit(links, "early", 5, assign, #("x", "ghost"))
  io.println(
    "Previous engine committed an acceptance, refusal, timer and broken reference",
  )
}
