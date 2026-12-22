//// The upgrade of older installations through the `adopt` file and a first
//// release, run by `scripts/qualify` on what 0.1 (`5e8e15a`), the last
//// release before these files (`125af44`) and the layout before claims named
//// their turn (`afa6f21`) wrote, after a crash. The first has a table and a
//// journal of a million rows, the second such a journal.
////
//// `scripts/migrations` applies the same files with Cigogne, to 0.1 and to
//// 125af44, up and down, and compares every table.

import adopted_check
import alarm
import folio/codec
import folio/error
import folio/internal/moment
import folio/runtime.{Accepted, Refused}
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/option.{type Option, None, Some}
import gleam/string
import installed
import owed_check
import pog
import previous
import timing

@external(erlang, "folio_test_ffi", "micros")
fn micros() -> Int

/// The work the baseline armed in `scripts/previous_seed.gleam`: its
/// acceptance at caller time 5 armed slot `next` due at 6. The ID is the
/// baseline engine's own, so finding it unchanged shows that the timer was
/// kept and not armed anew.
const baseline_work =
  "work:c380a89866675011db8d8ff4f53fc16f7ba920dd5fc87fbc8b357a1b9c955b75"

pub fn main() -> Nil {
  let pool = installed.connect("postgres", pog.pool_size(_, 4))
  baseline(pool)
  broken_reference(pool)
  last_release(pool)
  layout(pool)
}

fn timed(work: fn() -> Nil) -> String {
  let start = micros()
  work()
  int.to_string({ micros() - start } / 1000) <> " ms"
}

/// The turn each claimed instance of a schema names, without the load that
/// `scripts/check` inserted.
fn claims(
  pool: process.Name(pog.Message),
  schema: String,
) -> List(Option(String)) {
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

fn baseline(pool: process.Name(pog.Message)) -> Nil {
  let #(definition, step) = previous.definition()
  let assert Error(error.SchemaChanged) = runtime.open(definition, pool)
  let adopted = timed(fn() { installed.adopt(pool, "legacy") })
  // The new code reads what is pending, and does not open before its release.
  let assert Ok(runtime.Comparison([runtime.Revision(0)], 0)) =
    runtime.compare(definition, pool, turns: 1000)
  let assert Error(error.SchemaChanged) = runtime.open(definition, pool)
  // The copy runs before the release, whose statements may take 4 seconds.
  // The fleet is stopped, so nothing writes the old table meanwhile.
  let copied =
    timed(fn() {
      installed.execute(pool, previous.sums)
      let assert Ok(pog.Returned(1_000_001, _)) =
        pog.query(previous.copy_sums)
        |> pog.timeout(60_000)
        |> pog.execute(pog.named_connection(pool))
      Nil
    })
  let released =
    timed(fn() {
      installed.release(pool, "legacy", 1, ["DROP TABLE legacy.totals"])
    })
  let db = runtime.checked(installed.open(definition, pool))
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
    recorded: runtime.Recorded("step", Accepted("1")),
    identity: "step:x",
    command: "eA.Mg",
    time:,
    ..,
  ) = start
  assert time == moment.timestamp(5)
  let assert True = string.contains(start.trace, baseline_work)
  let assert Ok(Some(negative)) = runtime.audit(db, "negative")
  let assert runtime.Audit(
    recorded: runtime.Recorded("step", Refused(refused)),
    identity: "step:x",
    command: "eA.LTE",
    time:,
    ..,
  ) = negative
  assert time == moment.timestamp(5)
  let assert True = refused == refusal
  // Its traces hold rows of tables that are gone, not a port's state.
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(db, "start")
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(db, "negative")
  let assert Ok(runtime.Backlog(pending: 1, oldest_due: Some(oldest), ..)) =
    runtime.backlog(db)
  // The baseline armed its timer at its caller's time 6: long due by the
  // database clock.
  let assert Ok([old]) = runtime.ready(db, 2)
  let assert True = runtime.id(old) == baseline_work
  assert runtime.due(old) == moment.timestamp(6)
  assert oldest == runtime.due(old)
  let assert "step" = runtime.workflow(old)
  // Duplicates of the baseline's submissions answer what it recorded.
  let assert Ok(#(_, Accepted(1))) =
    runtime.submit(db, "start", step, #("x", 2))
  let assert Ok(#(_, Refused("negative"))) =
    runtime.submit(db, "negative", step, #("x", -1))
  let assert Ok(Some(again)) = runtime.audit(db, "start")
  let assert True = again == start
  let assert Ok(Some(again)) = runtime.audit(db, "negative")
  let assert True = again == negative
  // Its successor is armed one millisecond after this turn.
  let assert Ok(_) = runtime.deliver(db, old)
  let assert Ok(runtime.Reproduced) =
    runtime.replay_delivery(db, runtime.id(old))
  let assert [Some(turn)] = claims(pool, "legacy")
  let assert True = turn == baseline_work
  let assert Ok(_) = runtime.deliver(db, old)
  let assert Ok(runtime.Backlog(pending: 1, ..)) = runtime.backlog(db)
  let assert [fresh] = timing.ready(db, 1, 2)
  let assert Ok(_) = runtime.deliver(db, fresh)
  let sum = fn(id) {
    installed.number(
      pool,
      "SELECT sum FROM legacy.sums WHERE id = '" <> id <> "'",
    )
  }
  let assert #(3, 1_000_000) = #(sum("x"), sum("load1000000"))
  let assert 1_000_001 =
    installed.number(pool, "SELECT count(*) FROM legacy.sums")
  let assert Ok([]) = runtime.ready(db, 1)
  // Nothing remains, due or future.
  let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(db)
  io.println(
    "Adoption after a crash retained both outcomes 0.1 recorded at their original time, kept its timer and resumed it over a million rows and a million turns (adopt "
    <> adopted
    <> ", copy "
    <> copied
    <> ", release "
    <> released
    <> ")",
  )
}

/// A broken reference the baseline recorded. No turn comes to one any more, so
/// its receipt is a fault to read. It still keeps its ID and its trace.
fn broken_reference(pool: process.Name(pog.Message)) -> Nil {
  let #(definition, assign) = previous.linked()
  installed.adopt(pool, "legacy_links")
  installed.release(pool, "legacy_links", 1, previous.links)
  let db = runtime.checked(installed.open(definition, pool))
  let assert Error(error.Corrupt("reference aliases")) =
    runtime.audit(db, "early")
  let assert 1 =
    installed.number(
      pool,
      "SELECT count(*) FROM legacy_links.folio_journal WHERE id = 'input:early' AND moment = 5 AND trace::text = '"
        <> previous.broken_reference_trace
        <> "'",
    )
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(db, "early")
  let assert Error(error.Corrupt("reference aliases")) =
    runtime.submit(db, "early", assign, #("x", "ghost"))
  let assert Error(error.ReusedId) =
    runtime.submit(db, "early", assign, #("x", "other"))
  // The same command is a refusal now, and reproduces.
  let assert Ok(#(_, Refused("no owner"))) =
    runtime.submit(db, "late", assign, #("y", "ghost"))
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "late")
  io.println(
    "A broken reference 0.1 recorded was corrupt to audit and to submit again after the adoption, kept its ID, and the same command is refused now",
  )
}

fn last_release(pool: process.Name(pog.Message)) -> Nil {
  let adopted = timed(fn() { installed.adopt(pool, "alarms") })
  adopted_check.run(pool)
  installed.adopt(pool, "office")
  owed_check.run(pool)
  let assert 1_000_000 =
    installed.number(
      pool,
      "SELECT count(*) FROM alarms.folio_journal WHERE starts_with(id, 'input:load')",
    )
  io.println("125af44 was adopted over a million turns in " <> adopted)
}

/// The layout just before claims named their turn, written by that engine in
/// `scripts/layout_seed.gleam`.
fn layout(pool: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = alarm.new("layout", alarm.postgres("layout"))
  let assert Error(error.SchemaChanged) = runtime.open(app.definition, pool)
  installed.adopt(pool, "layout")
  installed.release(pool, "layout", 1, alarm.release("layout"))
  let s = runtime.checked(installed.open(app.definition, pool))
  let assert [None] = claims(pool, "layout")
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(s, "loud", app.set, "loud")
  let assert [None] = claims(pool, "layout")
  let assert [ring] = timing.ready(s, 1, 2)
  let assert Ok(#(_, runtime.Recorded("ring", Accepted("1")))) =
    runtime.deliver(s, ring)
  let assert [Some(rang), None] = claims(pool, "layout")
  let assert True = rang == runtime.id(ring)
  io.println(
    "The layout before claims named their turn was adopted, kept its receipt and delivered its deadline",
  )
}
