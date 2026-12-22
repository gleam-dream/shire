//// Continues `replay_check` on a copy of its schema made with `pg_dump`
//// and `pg_restore` (see `scripts/check`): kept evidence replays the same
//// on the copy, and `prune_traces` removes it with the rest of the trace.

import capped.{Rules, first}
import folio/error
import folio/runtime.{Diverged, Refused, Reproduced}
import gleam/erlang/process
import gleam/io
import gleam/option.{Some}
import gleam/time/duration
import installed
import pog
import replay_check.{reopen}

pub fn main() -> Nil {
  let pool = installed.connect("replays_restored", pog.pool_size(_, 4))
  let calls = process.new_subject()
  let #(app, s) = reopen(pool, first, calls)
  let assert Ok(Reproduced) = runtime.replay(s, "kept")
  let assert Ok(Reproduced) = runtime.replay(s, "early")
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "over")
  let assert Error(error.Corrupt("journal")) = runtime.replay(s, "damaged")
  let #(_, lowered) = reopen(pool, Rules(..first, level: 9), calls)
  let assert Ok(Diverged) = runtime.replay(lowered, "kept")
  let assert Ok(Reproduced) = runtime.replay(lowered, "fresh")
  // Pruning removes the evidence; the receipt still deduplicates.
  process.sleep(5)
  let assert Ok(pruned) =
    runtime.prune_traces(s, duration.milliseconds(1), 1000)
  let assert True = pruned >= 3
  let assert Error(error.TraceExpired) = runtime.replay(s, "kept")
  let assert Error(error.TraceExpired) = runtime.replay(s, "early")
  let assert Ok(Some(audit)) = runtime.audit(s, "kept")
  let assert "null" = audit.trace
  let assert Ok(#(_, Refused("cap"))) = runtime.submit(s, "kept", app.set, "b")
  let assert Ok(#(_, Refused("no owner"))) =
    runtime.submit(s, "early", app.alias, #("x", "ghost"))
  let assert Ok(runtime.Backlog(0, 0, 0, _)) = runtime.backlog(s)
  let assert Error(Nil) = process.receive(calls, 0)
  io.println(
    "postgres: restored refusals replayed as on the source, and pruning removed their evidence while their receipts still deduplicated",
  )
}
