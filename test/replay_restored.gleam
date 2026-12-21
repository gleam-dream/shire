//// Continues `replay_check` on a copy of its schema made with `pg_dump`
//// and `pg_restore` (see `scripts/check`): kept evidence replays the same
//// on the copy, and `prune_traces` removes it with the rest of the trace.

import capped.{Writer}
import folio/error
import folio/runtime
import gleam/erlang/process
import gleam/io
import gleam/option.{Some}
import gleam/otp/actor
import gleam/string
import pog
import replay_check.{first, reopen}

@external(erlang, "folio_test_ffi", "socket")
fn socket() -> String

fn connect() -> process.Name(pog.Message) {
  let assert True = socket() != ""
  let name = process.new_name("folio_restored")
  let config =
    pog.default_config(name)
    |> pog.host(socket())
    |> pog.user("folio_test")
    |> pog.database("replays_restored")
    |> pog.port(5432)
    |> pog.pool_size(4)
  let assert Ok(actor.Started(_, _)) = pog.start(config)
  name
}

pub fn main() -> Nil {
  let pool = connect()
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
