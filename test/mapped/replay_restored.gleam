//// Continues `replay_check` on a copy of its schema made with `pg_dump`
//// and `pg_restore` (see `scripts/mapped`): kept evidence replays the same
//// on the copy, and `prune_traces` removes it with the rest of the trace.

import folio/error
import folio/runtime
import gleam/erlang/process
import gleam/io
import gleam/option.{Some}
import gleam/string
import installed
import mapped/capped.{Writer}
import mapped/replay_check.{first, reopen}
import pog

pub fn main() -> Nil {
  let pool = installed.connect("mapped_restored", pog.pool_size(_, 4))
  let calls = process.new_subject()
  let #(app, s) = reopen(pool, first, calls)
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "kept")
  let assert Ok(runtime.ReferenceViolated("aliases")) =
    runtime.replay(s, "kept-alias")
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "over")
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "early")
  let assert Error(error.Corrupt("journal")) = runtime.replay(s, "damaged")
  let #(_, lowered) = reopen(pool, Writer(9, "ghost", "n", False), calls)
  let assert Ok(runtime.Diverged) = runtime.replay(lowered, "kept")
  let assert Ok(runtime.ReferenceViolated("aliases")) =
    runtime.replay(lowered, "kept-alias")
  // Pruning removes the kept proposal with the trace; the receipt still
  // deduplicates.
  process.sleep(5)
  let assert Ok(pruned) = runtime.prune_traces(s, 1, 1000)
  let assert True = pruned >= 2
  let assert Error(error.TraceExpired) = runtime.replay(s, "kept")
  let assert Error(error.TraceExpired) = runtime.replay(s, "kept-alias")
  let assert Ok(Some(audit)) = runtime.audit(s, "kept")
  let assert False = string.contains(audit.trace, "rejected")
  let assert Ok(#(_, runtime.InvariantViolation("cap"))) =
    runtime.submit(s, "kept", app.set, "b")
  let assert Ok(#(_, runtime.ReferenceViolation("aliases"))) =
    runtime.submit(s, "kept-alias", app.alias, "y")
  let assert Ok(runtime.Backlog(0, 0, 0, _)) = runtime.backlog(s)
  let assert Error(Nil) = process.receive(calls, 0)
  io.println(
    "postgres: restored refusals replayed as on the source, and pruning removed their kept proposals while their receipts still deduplicated",
  )
}
