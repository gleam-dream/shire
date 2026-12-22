//// Replay of recorded turns under changed rules, in memory: a refusal, an
//// owed answer and an acceptance each reproduce only while the rules still
//// come to the same reply, state and effects. Replay changes nothing, and a
//// duplicate still returns the recorded outcome.

import capped.{type Capped, Rules, first}
import folio/port.{type Memory}
import folio/runtime.{Accepted, Diverged, Owed, Refused, Reproduced}
import gleam/dict
import gleam/list
import gleam/option.{Some}

@external(erlang, "replay_test_ffi", "writer")
fn rules() -> capped.Rules

@external(erlang, "replay_test_ffi", "use_writer")
fn use_rules(rules: capped.Rules) -> Nil

type Store =
  runtime.Store(Memory(capped.Kept))

fn fixture() -> #(Capped(Memory(capped.Kept)), Store) {
  let app = capped.new(capped.memory(), rules)
  #(app, runtime.checked(runtime.memory(app.definition, capped.none())))
}

/// Record a turn under `before`, then replay it under each of the other
/// rules. Whatever they say, replay leaves the data and the queue alone, and
/// a duplicate answers what was recorded.
fn replays(
  before: capped.Rules,
  submit: fn(Capped(Memory(capped.Kept)), Store) ->
    #(Store, runtime.Outcome(Nil, String)),
  recorded: runtime.Outcome(Nil, String),
  queued: Int,
  after: List(#(capped.Rules, runtime.Replay)),
) -> Nil {
  use_rules(before)
  let #(app, s) = fixture()
  let #(s, outcome) = submit(app, s)
  assert outcome == recorded
  let data = runtime.data(s)
  let assert Ok(tickets) = runtime.ready(s, 10)
  assert list.length(tickets) == queued
  use #(rules, expected) <- list.each(after)
  use_rules(rules)
  assert runtime.replay(s, "turn") == Ok(expected)
  let #(s, again) = submit(app, s)
  assert again == recorded
  assert runtime.data(s) == data
  assert runtime.ready(s, 10) == Ok(tickets)
}

fn set(app: Capped(m), s: runtime.Store(m)) {
  let assert Ok(answer) = runtime.submit(s, "turn", app.set, "a")
  answer
}

fn alias(app: Capped(m), s: runtime.Store(m)) {
  let assert Ok(answer) = runtime.submit(s, "turn", app.alias, #("x", "ghost"))
  answer
}

pub fn a_refusal_test() -> Nil {
  replays(first, set, Refused("cap"), 0, [
    #(first, Reproduced),
    // The same message would now be accepted, or refused for another reason.
    #(Rules(..first, level: 9), Diverged),
    #(Rules(..first, level: 9, owes: True), Diverged),
    #(Rules(..first, reason: "limit"), Diverged),
    // A refusal proposes no level and no effects, so these are the same.
    #(Rules(..first, level: 12), Reproduced),
    #(Rules(..first, note: "m"), Reproduced),
  ])
}

pub fn an_acceptance_test() -> Nil {
  let low = Rules(..first, level: 9)
  replays(low, set, Accepted(Nil), 2, [
    #(low, Reproduced),
    #(Rules(..low, level: 8), Diverged),
    #(Rules(..low, note: "m"), Diverged),
    #(Rules(..low, owes: True), Diverged),
    #(first, Diverged),
    #(Rules(..low, reason: "limit"), Reproduced),
  ])
}

pub fn an_owed_answer_test() -> Nil {
  let owing = Rules(..first, level: 9, owes: True)
  replays(owing, set, Owed, 2, [
    #(owing, Reproduced),
    #(Rules(..owing, owes: False), Diverged),
  ])
}

pub fn a_refusal_from_a_fact_test() -> Nil {
  replays(first, alias, Refused("no owner"), 0, [
    #(first, Reproduced),
    #(Rules(..first, strict: False), Diverged),
  ])
}

/// The number of the rules is in the receipt, unless it is 0.
pub fn the_number_of_the_rules_test() -> Nil {
  let trace = fn(number) {
    use_rules(Rules(..first, number:))
    let #(app, s) = fixture()
    let #(s, _) = set(app, s)
    let assert Ok(Reproduced) = runtime.replay(s, "turn")
    let assert Ok(Some(audit)) = runtime.audit(s, "turn")
    audit.trace
  }
  let assert "{\"v\":2,\"revision\":1,\"formats\":" <> kept = trace(0)
  assert trace(3) == "{\"v\":2,\"revision\":1,\"rules\":3,\"formats\":" <> kept
}

/// Replay decides from the recorded fact, not from what is there now.
pub fn a_fact_that_changed_since_test() -> Nil {
  use_rules(first)
  let #(app, s) = fixture()
  let #(s, _) = alias(app, s)
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "own", app.own, "ghost")
  let assert Ok(Reproduced) = runtime.replay(s, "turn")
  let assert Ok(#(s, Refused("no owner"))) =
    runtime.submit(s, "turn", app.alias, #("x", "ghost"))
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "again", app.alias, #("x", "ghost"))
  assert runtime.data(s).aliases == dict.from_list([#("x", "ghost")])
  Nil
}
