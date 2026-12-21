//// Replay of refused turns on PostgreSQL, run by `postgres_check`. The
//// same schema is reopened under the same contract with changed decision
//// code, as a redeployment would, so no compatibility refusal takes part.
//// Every handle has a receiver connected to the outlet, which replay must
//// never call. `replay_restored` continues on a restored copy of the
//// schema this leaves behind.

import folio/error
import folio/port
import folio/runtime
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import mapped/capped.{type Capped, Writer}
import mapped/installed
import pog

pub const schema = "replays"

/// The writer that recorded every refusal here.
pub const first = Writer(11, "ghost", "n", False)

fn writer(w: capped.Writer) -> fn() -> capped.Writer {
  fn() { w }
}

/// Open the schema with `w`'s decisions and a receiver that reports each
/// call to `calls`.
pub fn reopen(
  pool: process.Name(pog.Message),
  w: capped.Writer,
  calls: Subject(String),
) -> #(Capped(port.Postgres), runtime.Store(port.Postgres)) {
  let assert Ok(app) = capped.new(schema, writer(w))
  let assert Ok(s) = runtime.open(app.definition, pool)
  let assert Ok(s) =
    runtime.connect(s, app.out, fn(id, _, _) {
      process.send(calls, id)
      Ok(Nil)
    })
  #(app, s)
}

/// Replace a receipt's trace with other text, as an earlier release or a
/// damaged row would hold it.
pub fn rewrite(
  pool: process.Name(pog.Message),
  id: String,
  trace: String,
) -> Nil {
  let assert Ok(pog.Returned(1, _)) =
    pog.query(
      "UPDATE "
      <> schema
      <> ".folio_journal SET trace=$2::text::json WHERE id=$1",
    )
    |> pog.parameter(pog.text("input:" <> id))
    |> pog.parameter(pog.text(trace))
    |> pog.execute(pog.named_connection(pool))
  Nil
}

/// Nothing was applied, armed or delivered by the refusals or by replay.
pub fn untouched(
  app: Capped(port.Postgres),
  s: runtime.Store(port.Postgres),
) -> Nil {
  let assert Ok(None) = runtime.inspect(s, app.level("a"))
  let assert Ok(None) = runtime.inspect(s, app.alias_of("x"))
  let assert Ok([]) = runtime.inspect(s, app.notes)
  let assert Ok(runtime.Backlog(0, 0, 0, None)) = runtime.backlog(s)
  Nil
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  let calls = process.new_subject()
  let assert Ok(app) = capped.new(schema, writer(first))
  let assert Ok(_) = installed.store(app.definition, pool)
  let #(app, s) = reopen(pool, first, calls)
  let assert Ok(#(_, runtime.InvariantViolation("cap"))) =
    runtime.submit(s, "over", app.set, "a")
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(s, "ann", app.own, "ann")
  let assert Ok(#(_, runtime.ReferenceViolation("aliases"))) =
    runtime.submit(s, "early", app.alias, "x")
  untouched(app, s)
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "over")
  let assert Ok(runtime.ReferenceViolated("aliases")) =
    runtime.replay(s, "early")
  // Each changed writer, and what replay of the breach and the broken
  // reference must report under it.
  list.each(
    [
      #(
        Writer(9, "ghost", "n", False),
        runtime.Diverged,
        runtime.ReferenceViolated("aliases"),
      ),
      #(
        Writer(12, "ghost", "n", False),
        runtime.Diverged,
        runtime.ReferenceViolated("aliases"),
      ),
      #(Writer(11, "ghost", "m", False), runtime.Diverged, runtime.Diverged),
      #(Writer(11, "ghost", "n", True), runtime.Diverged, runtime.Diverged),
      #(Writer(11, "ann", "n", False), runtime.Reproduced, runtime.Diverged),
      #(first, runtime.Reproduced, runtime.ReferenceViolated("aliases")),
    ],
    fn(case_) {
      let #(w, over, early) = case_
      let #(app, s) = reopen(pool, w, calls)
      let replayed = #(runtime.replay(s, "over"), runtime.replay(s, "early"))
      let assert True = replayed == #(Ok(over), Ok(early))
        as string.inspect(#(w, replayed))
      // A duplicate returns the recorded outcome even where replay
      // diverges.
      let assert Ok(#(_, runtime.InvariantViolation("cap"))) =
        runtime.submit(s, "over", app.set, "a")
      let assert Ok(#(_, runtime.ReferenceViolation("aliases"))) =
        runtime.submit(s, "early", app.alias, "x")
      untouched(app, s)
    },
  )
  let assert Error(Nil) = process.receive(calls, 0)
  // Refusals that stay as recorded, for `replay_restored`.
  let #(app, s) = reopen(pool, first, calls)
  let assert Ok(#(_, runtime.InvariantViolation("cap"))) =
    runtime.submit(s, "kept", app.set, "b")
  let assert Ok(#(_, runtime.ReferenceViolation("aliases"))) =
    runtime.submit(s, "kept-alias", app.alias, "y")
  // Evidence of this version that does not decode is corruption, not a
  // missing proposal.
  let assert Ok(#(_, runtime.InvariantViolation("cap"))) =
    runtime.submit(s, "damaged", app.set, "c")
  rewrite(
    pool,
    "damaged",
    string.drop_end(capped.breach_before, 1)
      <> ",\"rejected\":{\"version\":1,\"answer\":\"\"}}",
  )
  let assert Error(error.Corrupt("journal")) = runtime.replay(s, "damaged")
  // Records written before refused proposals were kept: the same receipts,
  // with the traces that release wrote. They audit and deduplicate as
  // before, and replay reports that their evidence is insufficient.
  rewrite(pool, "over", capped.breach_before)
  rewrite(pool, "early", capped.broken_before)
  let assert Ok(Some(audit)) = runtime.audit(s, "over")
  let assert True = audit.trace == capped.breach_before
  let assert runtime.Recorded("set", runtime.InvariantViolation("cap")) =
    audit.recorded
  let assert Ok(Some(audit)) = runtime.audit(s, "early")
  let assert True = audit.trace == capped.broken_before
  let assert runtime.Recorded("alias", runtime.ReferenceViolation("aliases")) =
    audit.recorded
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "over")
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "early")
  let assert Ok(#(_, runtime.InvariantViolation("cap"))) =
    runtime.submit(s, "over", app.set, "a")
  let assert Ok(#(_, runtime.ReferenceViolation("aliases"))) =
    runtime.submit(s, "early", app.alias, "x")
  untouched(app, s)
  let assert Error(Nil) = process.receive(calls, 0)
  // The working control: the review's lowered proposal is accepted by a
  // fresh turn, and its publication reaches the receiver once.
  let #(lowered, s) = reopen(pool, Writer(9, "ann", "n", False), calls)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(s, "fresh", lowered.set, "a")
  let assert Ok(Some(9)) = runtime.inspect(s, lowered.level("a"))
  let assert Ok(tickets) = runtime.ready(s, 10)
  let assert 2 = list.length(tickets)
  list.each(tickets, fn(t) {
    let assert Ok(_) = runtime.deliver(s, t)
  })
  let assert Ok(_) = process.receive(calls, 0)
  let assert Error(Nil) = process.receive(calls, 0)
  let assert Ok([#("n", "n")]) = runtime.inspect(s, lowered.notes)
  io.println(
    "postgres: replay of refused turns compared the kept proposal under six reopened writers without writing, queueing or calling the receiver; duplicates kept their outcome; damaged evidence was corrupt and records without it had insufficient evidence",
  )
}
