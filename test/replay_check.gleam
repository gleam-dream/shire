//// Replay of refused turns on PostgreSQL, run by `postgres_check`: the
//// same schema reopened with changed decision code, as a redeployment
//// would, and records written before refused proposals were kept.

import capped.{type Capped, Writer}
import folio/runtime
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import installed
import pog

const schema = "replays"

fn writer(w: capped.Writer) -> fn() -> capped.Writer {
  fn() { w }
}

fn reopen(
  pool: process.Name(pog.Message),
  w: capped.Writer,
) -> #(Capped, runtime.Store(runtime.Postgres)) {
  let assert Ok(app) = capped.new(schema, writer(w))
  let assert Ok(s) = runtime.open(app.definition, pool)
  #(app, s)
}

/// Replace a receipt's trace with the text an earlier release wrote.
fn rewrite(pool: process.Name(pog.Message), id: String, trace: String) -> Nil {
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

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  let first = Writer(11, "ghost", "n")
  let assert Ok(app) = capped.new(schema, writer(first))
  let assert Ok(s) = installed.store(app.definition, pool)
  let assert Ok(#(_, runtime.InvariantViolation("cap"))) =
    runtime.submit(s, "over", app.set, "a")
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(s, "ann", app.own, "ann")
  let assert Ok(#(_, runtime.ReferenceViolation("aliases"))) =
    runtime.submit(s, "early", app.alias, "x")
  // The rejected writes and effects were kept as evidence only.
  let assert Ok(None) = runtime.inspect(s, app.level("a"))
  let assert Ok(None) = runtime.inspect(s, app.alias_of("x"))
  let assert Ok([]) = runtime.ready(s, 10)
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "over")
  let assert Ok(runtime.ReferenceViolated("aliases")) =
    runtime.replay(s, "early")
  // Each changed writer, and what replay of the breach and the broken
  // reference must report under it.
  list.each(
    [
      #(
        Writer(9, "ghost", "n"),
        runtime.Diverged,
        runtime.ReferenceViolated("aliases"),
      ),
      #(
        Writer(12, "ghost", "n"),
        runtime.Diverged,
        runtime.ReferenceViolated("aliases"),
      ),
      #(Writer(11, "ghost", "m"), runtime.Diverged, runtime.Diverged),
      #(Writer(11, "ann", "n"), runtime.Reproduced, runtime.Diverged),
      #(first, runtime.Reproduced, runtime.ReferenceViolated("aliases")),
    ],
    fn(case_) {
      let #(w, over, early) = case_
      let #(_, s) = reopen(pool, w)
      let replayed = #(runtime.replay(s, "over"), runtime.replay(s, "early"))
      let assert True = replayed == #(Ok(over), Ok(early))
        as string.inspect(#(w, replayed))
    },
  )
  // The review's case: the lowered proposal is accepted by a fresh turn.
  let #(lowered, s) = reopen(pool, Writer(9, "ann", "n"))
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(s, "fresh", lowered.set, "a")
  let assert Ok(Some(9)) = runtime.inspect(s, lowered.level("a"))
  // Records written before refused proposals were kept: the same receipts,
  // with the traces that release wrote. They audit and deduplicate as
  // before, and replay cannot verify them.
  rewrite(pool, "over", capped.breach_before)
  rewrite(pool, "early", capped.broken_before)
  let #(app, s) = reopen(pool, first)
  let assert Ok(Some(audit)) = runtime.audit(s, "over")
  let assert True = audit.trace == capped.breach_before
  let assert runtime.Recorded("set", runtime.InvariantViolation("cap")) =
    audit.recorded
  let assert Ok(Some(audit)) = runtime.audit(s, "early")
  let assert True = audit.trace == capped.broken_before
  let assert runtime.Recorded("alias", runtime.ReferenceViolation("aliases")) =
    audit.recorded
  let assert Ok(runtime.Unverifiable) = runtime.replay(s, "over")
  let assert Ok(runtime.Unverifiable) = runtime.replay(s, "early")
  let assert Ok(#(_, runtime.InvariantViolation("cap"))) =
    runtime.submit(s, "over", app.set, "a")
  let assert Ok(#(_, runtime.ReferenceViolation("aliases"))) =
    runtime.submit(s, "early", app.alias, "x")
  io.println(
    "postgres: replay of refused turns compared the kept proposal under five reopened writers; records without it replayed as unverifiable",
  )
}
