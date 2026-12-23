//// Replay on PostgreSQL, run by `postgres_check`. The same tables are
//// reopened under the same contract with changed decision code, as a
//// redeployment would, so no compatibility refusal takes part. Every handle
//// has a receiver connected to the outlet, which replay must never call.
//// `replay_restored` continues on a restored copy of the schema this leaves
//// behind.

import capped.{type Capped, Rules, first}
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import installed
import pog
import shire/error
import shire/port.{type Postgres}
import shire/runtime.{Accepted, Comparison, Diverged, Refused, Reproduced, Turn}

/// Open the schema with these rules and a receiver that reports each call
/// to `calls`.
pub fn reopen(
  pool: process.Name(pog.Message),
  rules: capped.Rules,
  calls: Subject(String),
) -> #(Capped(Postgres), runtime.Store(Postgres)) {
  let app = capped.new(capped.postgres(), fn() { rules })
  let assert Ok(s) =
    installed.open(app.definition, pool)
    |> runtime.checked
    |> runtime.connect(
      app.out,
      one_at_a_time_by: fn(_) { "" },
      to: fn(id, _, _) {
        process.send(calls, id)
        Ok(Nil)
      },
    )
  #(app, s)
}

/// What the comparison says of the definition with these rules.
fn compared(
  pool: process.Name(pog.Message),
  rules: capped.Rules,
) -> runtime.Comparison {
  let app = capped.new(capped.postgres(), fn() { rules })
  let assert Ok(found) = runtime.compare(app.definition, pool, turns: 1000)
  found
}

/// Rules with another number decide no turn of the first again, and the first
/// none of theirs, although both serve the same tables at once.
fn numbered(pool: process.Name(pog.Message), calls: Subject(String)) -> Nil {
  let second = Rules(..first, reason: "limit", number: 2)
  let assert Comparison([], 0) = compared(pool, second)
  let #(_, old) = reopen(pool, first, calls)
  let #(app, new) = reopen(pool, second, calls)
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(new, "over")
  let assert Ok(#(_, Refused("limit"))) =
    runtime.submit(new, "second", app.set, "d")
  let assert Ok(Reproduced) = runtime.replay(new, "second")
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(old, "second")
  let assert Comparison([], 1) = compared(pool, second)
  let assert Comparison([], 2) = compared(pool, first)
  // The same change under the same number.
  let assert Comparison([Turn("input:second", "set", Diverged)], 1) =
    compared(pool, Rules(..second, reason: "cap"))
  // Only the latest turn is asked for.
  let latest = fn(definition, turns) {
    runtime.compare(definition, pool, turns:)
  }
  let first_app = capped.new(capped.postgres(), fn() { first })
  let assert Ok(Comparison([], 0)) = latest(first_app.definition, 1)
  let assert Error(error.Invalid("turns")) = latest(first_app.definition, 0)
  let assert Error(error.Invalid("turns")) = latest(first_app.definition, 1001)
  // Rules that raise: only the build gets an answer.
  let once = process.new_subject()
  process.send(once, second)
  let raising =
    capped.new(capped.postgres(), fn() {
      let assert Ok(rules) = process.receive(once, 0)
      rules
    })
  let assert Ok(Comparison([Turn("input:second", "set", Diverged)], 1)) =
    latest(raising.definition, 1000)
  io.println(
    "postgres: the comparison named the turns that changed rules decide otherwise, and decided a turn only under its own number of the rules",
  )
}

/// The trace of a turn whose port was not recorded yet.
const unrecorded = "{\"v\":1,\"revision\":1}"

/// Replace a receipt's trace with other text, as an earlier release of the
/// application or a damaged row would hold it.
fn rewrite(pool: process.Name(pog.Message), id: String, trace: String) -> Nil {
  let assert Ok(pog.Returned(1, _)) =
    pog.query(
      "UPDATE replays.shire_journal SET trace=$2::text::json WHERE id=$1",
    )
    |> pog.parameter(pog.text("input:" <> id))
    |> pog.parameter(pog.text(trace))
    |> pog.execute(pog.named_connection(pool))
  Nil
}

/// Nothing was applied, armed or delivered by the refusals or by replay.
fn untouched(
  pool: process.Name(pog.Message),
  s: runtime.Store(Postgres),
) -> Nil {
  let assert 0 =
    installed.number(
      pool,
      "SELECT (SELECT count(*) FROM replays.levels) + (SELECT count(*) FROM replays.aliases)",
    )
  let assert Ok(runtime.Backlog(0, 0, 0, None)) = runtime.backlog(s)
  Nil
}

/// One scenario, for `scripts/planted`.
pub fn main() -> Nil {
  let pool = installed.connect("postgres", pog.pool_size(_, 2))
  installed.new(pool, "replays", 1, capped.tables)
  case scenario() {
    "unread" -> unread(pool)
    other -> panic as other
  }
}

@external(erlang, "shire_test_ffi", "scenario")
fn scenario() -> String

/// Whatever is wrong with what a turn came to, a record that cannot be read is
/// corrupt. One that can be read and says something else diverged.
fn unread(pool: process.Name(pog.Message)) -> Nil {
  let rules = Rules(..first, level: 9)
  let #(app, s) = reopen(pool, rules, process.new_subject())
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(s, "read", app.set, "read")
  let assert Ok(Some(audit)) = runtime.audit(s, "read")
  let assert Ok(#(_, after)) = string.split_once(audit.trace, "\"after\":\"")
  let digest = string.slice(after, 0, 64)
  let is = fn(expected: Result(runtime.Replay, error.Fault), label) {
    let found = runtime.replay(s, "read")
    let assert True = found == expected
      as { label <> ": " <> string.inspect(found) }
    // The comparison names it either way.
    let how = result.unwrap(expected, runtime.InsufficientEvidence)
    let assert Comparison([Turn("input:read", "set", named)], _) =
      compared(pool, rules)
    let assert True = named == how as label
    Nil
  }
  let journal = Error(error.Corrupt("journal"))
  let edits = [
    // The state after.
    #(digest, "gone", journal),
    #("\"" <> digest <> "\"", "7", journal),
    #("\"after\":", "\"later\":", journal),
    #("\"" <> digest <> "\"", "null", Ok(Diverged)),
    #(digest, string.repeat("0", 64), Ok(Diverged)),
    // The effects.
    #("\"effects\":[", "\"effects\":42,\"was\":[", journal),
    #("\"effects\":[", "\"effects\":[7,", journal),
    #("\"effects\":[", "\"effects\":[{\"cancel\":\"slot\"},", Ok(Diverged)),
    #("\"effects\":[", "\"effects\":[{\"cancel\":\"a\",\"b\":1},", journal),
    #(
      "\"effects\":[",
      "\"effects\":[{\"settle\":\"maybe\",\"body\":\"\"},",
      journal,
    ),
    #(
      "\"effects\":[",
      "\"effects\":[{\"settle\":\"ok\",\"body\":\"x\"},",
      Error(error.Corrupt("answer of set")),
    ),
    #(
      "\"effects\":[",
      "\"effects\":[{\"settle\":\"no\",\"body\":\"x\"},",
      Ok(Diverged),
    ),
    #("\"slot\":null", "\"slot\":0", journal),
    #("\"target\":\"note\"", "\"target\":\"gone\"", Ok(Diverged)),
    #(
      "\"target\":\"note\"",
      "\"target\":\"alias\"",
      Error(error.Corrupt("command of alias")),
    ),
    #("\"body\":\"n\"", "\"body\":\"m\"", Ok(Diverged)),
  ]
  list.each(edits, fn(edit) {
    let #(from, to, expected) = edit
    let assert Ok(#(before, rest)) = string.split_once(audit.trace, from)
    rewrite(pool, "read", before <> to <> rest)
    is(expected, from <> " " <> to)
  })
  rewrite(pool, "read", audit.trace)
  // The reply.
  let replies = [
    #("ok", "x", Error(error.Corrupt("answer of set"))),
    #("no", "x", Ok(Diverged)),
    #("owe", "", Ok(Diverged)),
    #("owe", "x", Error(error.Corrupt("receipt"))),
    #("maybe", "", Error(error.Corrupt("receipt"))),
  ]
  list.each(replies, fn(reply) {
    let #(result, detail, expected) = reply
    came_to(pool, result, detail)
    is(expected, result <> " " <> detail)
  })
  came_to(pool, "ok", "")
  let assert Ok(Reproduced) = runtime.replay(s, "read")
  let assert Ok(tickets) = runtime.ready(s, 10)
  list.each(tickets, fn(ticket) {
    let assert Ok(_) = runtime.deliver(s, ticket)
  })
  io.println(
    "postgres: a recorded reply, state after or effect that cannot be read was corrupt to replay, and one that says something else diverged",
  )
}

fn came_to(
  pool: process.Name(pog.Message),
  result: String,
  detail: String,
) -> Nil {
  let assert Ok(pog.Returned(1, _)) =
    pog.query(
      "UPDATE replays.shire_journal SET result=$1, detail=$2 WHERE id='input:read'",
    )
    |> pog.parameter(pog.text(result))
    |> pog.parameter(pog.text(detail))
    |> pog.execute(pog.named_connection(pool))
  Nil
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  let calls = process.new_subject()
  installed.new(pool, "replays", 1, capped.tables)
  let #(app, s) = reopen(pool, first, calls)
  let assert Ok(#(_, Refused("cap"))) = runtime.submit(s, "over", app.set, "a")
  let assert Ok(#(_, Refused("no owner"))) =
    runtime.submit(s, "early", app.alias, #("x", "ghost"))
  untouched(pool, s)
  // Each change of the rules, and what replay of the two refusals must
  // report under it.
  list.each(
    [
      #(Rules(..first, level: 9), Diverged, Reproduced),
      #(Rules(..first, level: 12), Reproduced, Reproduced),
      #(Rules(..first, reason: "limit"), Diverged, Reproduced),
      #(Rules(..first, note: "m"), Reproduced, Reproduced),
      #(Rules(..first, level: 9, owes: True), Diverged, Reproduced),
      #(Rules(..first, strict: False), Reproduced, Diverged),
      #(first, Reproduced, Reproduced),
    ],
    fn(case_) {
      let #(rules, over, early) = case_
      let #(app, s) = reopen(pool, rules, calls)
      let replayed = #(runtime.replay(s, "over"), runtime.replay(s, "early"))
      let assert True = replayed == #(Ok(over), Ok(early))
        as string.inspect(#(rules, replayed))
      // The comparison names the same turns, newest first.
      let expected =
        [#("early", "alias", early), #("over", "set", over)]
        |> list.filter(fn(turn) { turn.2 != Reproduced })
        |> list.map(fn(turn) { Turn("input:" <> turn.0, turn.1, turn.2) })
      let assert True = compared(pool, rules) == Comparison(expected, 2)
      // A duplicate returns the recorded outcome even where replay
      // diverges.
      let assert Ok(#(_, Refused("cap"))) =
        runtime.submit(s, "over", app.set, "a")
      let assert Ok(#(_, Refused("no owner"))) =
        runtime.submit(s, "early", app.alias, #("x", "ghost"))
      untouched(pool, s)
    },
  )
  numbered(pool, calls)
  let assert Error(Nil) = process.receive(calls, 0)
  // Rules that forget the owner meet the foreign key: a fault, and an unused
  // message ID.
  let #(lax, loose) = reopen(pool, Rules(..first, strict: False), calls)
  let assert Error(error.Constraint("alias_owner")) =
    runtime.submit(loose, "lax", lax.alias, #("x", "ghost"))
  let assert Ok(None) = runtime.audit(s, "lax")
  untouched(pool, s)
  // A refusal that stays as recorded, for `replay_restored`.
  let assert Ok(#(_, Refused("cap"))) = runtime.submit(s, "kept", app.set, "b")
  // Evidence that does not decode is corruption, not a missing record, and so
  // is a trace that Shire never wrote.
  let assert Ok(#(_, Refused("cap"))) =
    runtime.submit(s, "damaged", app.set, "c")
  list.each(["{}", "{\"revision\":1}", "{\"v\":2,\"revision\":1}"], fn(trace) {
    rewrite(pool, "damaged", trace)
    let assert Error(error.Corrupt("journal")) = runtime.replay(s, "damaged")
      as trace
  })
  rewrite(pool, "damaged", "{\"v\":1,\"revision\":1,\"formats\":\"f\"}")
  let assert Error(error.Corrupt("journal")) = runtime.replay(s, "damaged")
  let assert Comparison(
    [Turn("input:damaged", "set", runtime.InsufficientEvidence)],
    3,
  ) = compared(pool, first)
  // A turn from before its port was recorded audits and deduplicates as any
  // other, and replay reports that its evidence is insufficient.
  rewrite(pool, "over", unrecorded)
  let assert Ok(Some(audit)) = runtime.audit(s, "over")
  let assert True = audit.trace == unrecorded
  let assert runtime.Recorded("set", Refused("cap")) = audit.recorded
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "over")
  let assert Ok(#(_, Refused("cap"))) = runtime.submit(s, "over", app.set, "a")
  untouched(pool, s)
  let assert Error(Nil) = process.receive(calls, 0)
  // The working control: a lowered level is accepted by a fresh turn, and
  // its publication reaches the receiver once.
  let #(lowered, s) = reopen(pool, Rules(..first, level: 9), calls)
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(s, "fresh", lowered.set, "a")
  let assert 9 =
    installed.number(pool, "SELECT level FROM replays.levels WHERE id = 'a'")
  let assert Ok(tickets) = runtime.ready(s, 10)
  let assert 2 = list.length(tickets)
  list.each(tickets, fn(t) {
    let assert Ok(_) = runtime.deliver(s, t)
  })
  let assert Ok(_) = process.receive(calls, 0)
  let assert Error(Nil) = process.receive(calls, 0)
  let assert Ok(Reproduced) = runtime.replay(s, "fresh")
  unknown_results(pool, lowered, s)
  unread(pool)
  io.println(
    "postgres: replay of refused turns under seven reopened rules wrote nothing, queued nothing and called no receiver; duplicates kept their outcome; damaged evidence was corrupt, and a turn from before its port was recorded had insufficient evidence",
  )
}

/// Replace what a turn came to.
fn recorded_as(
  pool: process.Name(pog.Message),
  id: String,
  result: String,
  detail: String,
) -> Nil {
  let assert Ok(pog.Returned(1, _)) =
    pog.query(
      "UPDATE replays.shire_journal SET result=$2, detail=$3, trace=$4::text::json WHERE id=$1",
    )
    |> pog.parameter(pog.text(id))
    |> pog.parameter(pog.text(result))
    |> pog.parameter(pog.text(detail))
    |> pog.parameter(pog.text(unrecorded))
    |> pog.execute(pog.named_connection(pool))
  Nil
}

/// A receipt with a result that no turn comes to is damaged. It is a fault for
/// whoever asks, and it still keeps its ID: the turn does not run again.
fn unknown_results(
  pool: process.Name(pog.Message),
  app: Capped(Postgres),
  s: runtime.Store(Postgres),
) -> Nil {
  let rows = fn() {
    installed.number(
      pool,
      "SELECT (SELECT count(*) FROM replays.levels) * 1000000 + (SELECT count(*) FROM replays.owners) * 10000 + (SELECT count(*) FROM replays.shire_pending) * 100 + (SELECT count(*) FROM replays.shire_journal)",
    )
  }
  let assert Ok(#(_, Accepted(Nil))) = runtime.submit(s, "owner", app.own, "o")
  let before = rows()
  recorded_as(pool, "input:owner", "reference", "aliases")
  let damaged = Error(error.Corrupt("receipt"))
  let assert True = runtime.audit(s, "owner") |> result.replace(Nil) == damaged
  let assert True =
    runtime.submit(s, "owner", app.own, "o") |> result.replace(Nil) == damaged
  // It is still another command's ID.
  let assert Error(error.ReusedId) = runtime.submit(s, "owner", app.own, "p")
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "owner")
  let assert True = rows() == before

  let assert Ok(#(_, Accepted(Nil))) = runtime.submit(s, "again", app.set, "z")
  let assert Ok([ticket, ..others]) = runtime.ready(s, 10)
  // `replay_restored` expects a copy without pending work.
  list.each([ticket, ..others], fn(ticket) {
    let assert Ok(_) = runtime.deliver(s, ticket)
  })
  let before = rows()
  recorded_as(pool, runtime.id(ticket), "invariant", "cap")
  let assert True =
    runtime.audit_delivery(s, runtime.id(ticket)) |> result.replace(Nil)
    == damaged
  let assert True = runtime.deliver(s, ticket) |> result.replace(Nil) == damaged
  let assert Ok(runtime.InsufficientEvidence) =
    runtime.replay_delivery(s, runtime.id(ticket))
  let assert True = rows() == before
  io.println(
    "postgres: receipts with a result that no turn comes to were corrupt to audit, to submit again and to redeliver, kept their IDs, and ran nothing",
  )
}
