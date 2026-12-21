import folio/codec
import folio/data
import folio/error
import folio/runtime
import gleam/dynamic/decode as d
import gleam/io
import gleam/option.{type Option, None, Some}
import gleam/string
import installed
import mapped/alarm
import mapped/previous
import pog
import timing

/// The work the baseline armed in `scripts/previous_seed.gleam`: its
/// acceptance at caller time 5 armed slot `next` due at 6. The ID is the
/// baseline engine's own, so finding it unchanged shows the upgrade kept the
/// timer rather than arming a new one.
const baseline_work =
  "work:c380a89866675011db8d8ff4f53fc16f7ba920dd5fc87fbc8b357a1b9c955b75"

pub fn main() {
  let pool = installed.connect("upgrading", pog.pool_size(_, 4))
  let #(p, ep, sums) = previous.definition()
  let assert Error(error.SchemaChanged) = runtime.open(p, pool)
  let assert Ok(_) = runtime.migrate(p, pool)
  let assert Ok(db) = runtime.open(p, pool)
  // The claims of an older installation name no turn until their next one.
  let assert [None] = claims(pool, "legacy")
  // What the baseline recorded, read before anything new is submitted: a
  // resubmission would record a missing turn afresh and hide its loss. The
  // commands are the baseline's own encodings, which this release's codecs
  // still produce.
  let command = codec.pair(codec.text, codec.integer)
  let assert Ok("eA.Mg") = codec.encode(command, #("x", 2))
  let assert Ok("eA.LTE") = codec.encode(command, #("x", -1))
  let assert Ok(refusal) = codec.encode(codec.text, "negative")
  let assert Ok(Some(start)) = runtime.audit(db, "start")
  let assert runtime.Audit(
    recorded: runtime.Recorded("step", runtime.Accepted("1")),
    identity: "step:x",
    command: "eA.Mg",
    time: 5,
    ..,
  ) = start
  let assert True = string.contains(start.trace, baseline_work)
  let assert Ok(Some(negative)) = runtime.audit(db, "negative")
  let assert runtime.Audit(
    recorded: runtime.Recorded("step", runtime.Refused(refused)),
    identity: "step:x",
    command: "eA.LTE",
    time: 5,
    ..,
  ) = negative
  let assert True = refused == refusal
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "start")
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "negative")
  let assert Ok(runtime.Backlog(pending: 1, oldest_due: Some(6), ..)) =
    runtime.backlog(db)
  // The baseline armed its timer at its caller's time 6: long due by the
  // database clock.
  let assert Ok([old]) = runtime.ready(db, 2)
  let assert True = runtime.id(old) == baseline_work
  let assert 6 = runtime.due(old)
  let assert "step" = runtime.workflow(old)
  // Duplicates of the baseline's submissions answer what it recorded.
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(db, "start", ep, #("x", 2))
  let assert Ok(#(_, runtime.Refused("negative"))) =
    runtime.submit(db, "negative", ep, #("x", -1))
  let assert Ok(Some(again)) = runtime.audit(db, "start")
  let assert True = again == start
  let assert Ok(Some(again)) = runtime.audit(db, "negative")
  let assert True = again == negative
  // Its successor is armed one millisecond after this turn.
  let assert Ok(_) = runtime.deliver(db, old)
  let assert [Some(turn)] = claims(pool, "legacy")
  let assert True = turn == baseline_work
  let assert Ok(_) = runtime.deliver(db, old)
  let assert Ok(runtime.Backlog(pending: 1, ..)) = runtime.backlog(db)
  let assert [fresh] = timing.ready(db, 1, 2)
  let assert Ok(_) = runtime.deliver(db, fresh)
  let assert Ok(Some(3)) = runtime.inspect(db, data.reader(sums)("x"))
  let assert Ok(Some(1_000_000)) =
    runtime.inspect(db, data.reader(sums)("load1000000"))
  let assert Ok(1_000_001) = runtime.inspect(db, data.count(sums))
  let assert Error(error.ReadLimit("totals", 20)) =
    runtime.inspect(db, data.at_most(sums, 20))
  let assert Ok([]) = runtime.ready(db, 1)
  // Nothing remains, due or future.
  let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(db)
  io.println(
    "Crash recovery and baseline migration retained both recorded outcomes at their original time, kept the baseline timer and resumed it on a million-row table",
  )
  refused_before_kept(pool)
  named_claims(pool)
}

/// The turn each claimed instance of a schema names, without the load that
/// `scripts/check` inserted.
fn claims(pool, schema: String) -> List(Option(String)) {
  let assert Ok(found) =
    pog.query(
      "SELECT turn FROM "
      <> schema
      <> ".folio_instances WHERE NOT starts_with(owner, 'load:') ORDER BY owner",
    )
    |> pog.returning(d.at([0], d.optional(d.string)))
    |> pog.execute(pog.named_connection(pool))
  found.rows
}

/// The layout just before claims named their turn, written by that engine in
/// `scripts/layout_seed.gleam`, gains the column in place: its turn audits,
/// replays and deduplicates as before, and its deadline is delivered.
fn named_claims(pool) -> Nil {
  let assert Ok(app) = alarm.new("layout")
  let assert Error(error.SchemaChanged) = runtime.open(app.definition, pool)
  let assert Ok(Nil) = runtime.migrate(app.definition, pool)
  let assert Ok(Nil) = runtime.migrate(app.definition, pool)
  let assert Ok(s) = runtime.open(app.definition, pool)
  let assert [None] = claims(pool, "layout")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "loud")
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(s, "loud", app.set, "loud")
  let assert [None] = claims(pool, "layout")
  let assert [ring] = timing.ready(s, 1, 2)
  let assert Ok(#(_, runtime.Recorded("ring", runtime.Accepted("1")))) =
    runtime.deliver(s, ring)
  let assert [Some(rang), None] = claims(pool, "layout")
  let assert True = rang == runtime.id(ring)
  io.println(
    "The previous layout gained the claim's turn in place, kept its receipt and delivered its deadline",
  )
}

/// A broken reference the baseline recorded, before refused proposals were
/// kept: it audits and deduplicates as before, and replay cannot verify it.
fn refused_before_kept(pool) -> Nil {
  let #(p, assign) = previous.linked()
  let assert Ok(_) = runtime.migrate(p, pool)
  let assert Ok(db) = runtime.open(p, pool)
  let assert Ok(Some(audit)) = runtime.audit(db, "early")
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
