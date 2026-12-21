//// Written ports in memory, and the parts of `folio/port` that need no
//// database. `port_check` runs the shared scenarios and the PostgreSQL
//// behaviour.

import folio/error
import folio/port
import folio/runtime.{Accepted, Refused}
import gleam/dict
import gleam/option.{Some}
import ported.{type Ported, Rules, Tallies, plain}

@external(erlang, "replay_test_ffi", "writer")
fn rules() -> ported.Rules

@external(erlang, "replay_test_ffi", "use_writer")
fn use_rules(rules: ported.Rules) -> Nil

fn store(
  port: ported.AddPort(port.Memory(ported.Tallies)),
) -> #(
  Ported(port.Memory(ported.Tallies)),
  runtime.Store(port.Memory(ported.Tallies)),
) {
  use_rules(plain)
  let app = ported.new(3, port, ported.memory_notes(), rules)
  #(app, runtime.memory(app.definition, ported.none()))
}

pub fn scenario_test() -> Nil {
  let #(app, s) = store(ported.memory())
  let s =
    ported.scenario(s, app, fn(s, limit) {
      let assert Ok(tickets) = runtime.ready(s, limit)
      tickets
    })
  let assert True =
    runtime.data(s)
    == Tallies(
      counts: dict.from_list([#("a", 16), #("b", 1)]),
      notes: dict.from_list([#("b", 1)]),
      frozen: False,
    )
  Nil
}

pub fn facts_reach_decide_test() -> Nil {
  let #(app, _) = store(ported.memory())
  let s = runtime.memory(app.definition, Tallies(..ported.none(), frozen: True))
  let assert Ok(#(s, Refused("frozen"))) =
    runtime.submit(s, "x", app.add, #("a", 5))
  // A refusal saves nothing.
  let assert True = runtime.data(s) == Tallies(..ported.none(), frozen: True)
  Nil
}

pub fn a_raise_leaves_the_store_test() -> Nil {
  let raising =
    port.memory(
      load: fn(_, c: ported.Add) {
        case c.0 {
          "load" -> panic as "a raise in load"
          _ -> #(0, False)
        }
      },
      save: fn(_, _) { panic as "a raise in save" },
    )
  let #(app, s) = store(raising)
  let assert True =
    ported.raises(fn() { runtime.submit(s, "x", app.add, #("load", 5)) })
  let assert True =
    ported.raises(fn() { runtime.submit(s, "x", app.add, #("save", 5)) })
  let assert True = runtime.data(s) == ported.none()
  // The message ID is unused.
  let assert Ok(#(_, Refused("nothing"))) =
    runtime.submit(s, "x", app.add, #("save", 0))
  Nil
}

pub fn a_duplicate_never_loads_test() -> Nil {
  let once =
    port.memory(
      load: fn(all: ported.Tallies, _: ported.Add) {
        let assert True = dict.is_empty(all.counts)
        #(0, False)
      },
      save: fn(all, s) {
        Tallies(..all, counts: dict.from_list([#("a", s.after)]))
      },
    )
  let #(app, s) = store(once)
  let assert Ok(#(s, Accepted(5))) = runtime.submit(s, "x", app.add, #("a", 5))
  let assert Ok(#(_, Accepted(5))) = runtime.submit(s, "x", app.add, #("a", 5))
  let assert True =
    ported.raises(fn() { runtime.submit(s, "y", app.add, #("a", 5)) })
  Nil
}

pub fn checked_finds_a_wrong_save_test() -> Nil {
  let forgetful =
    port.memory(load: fn(_, _: ported.Add) { #(0, False) }, save: fn(all, _) {
      all
    })
  let #(app, s) = store(forgetful)
  // Unchecked, the mistake is silent.
  let assert Ok(#(_, Accepted(5))) = runtime.submit(s, "x", app.add, #("a", 5))
  let assert Error(error.Port(
    "the state loaded after the save is not the evolved state",
  )) = runtime.submit(runtime.checked(s), "x", app.add, #("a", 5))
  Nil
}

pub fn recorded_replay_test() -> Nil {
  let #(app, s) = store(ported.recorded(ported.memory()))
  ported.replays(s, app, use_rules)
  Nil
}

/// The second trace version, as text: a change here is a change of stored
/// data.
pub fn trace_text_test() -> Nil {
  let trace = fn(port, id, command) {
    let #(app, s) = store(port)
    let assert Ok(#(s, _)) = runtime.submit(s, id, app.add, command)
    let assert Ok(Some(audit)) = runtime.audit(s, id)
    audit.trace
  }
  let assert "{\"v\":2,\"revision\":3}" =
    trace(ported.memory(), "five", #("a", 5))
  // `after` is the SHA-256 of the evolved tally's text, "10".
  let assert "{\"v\":2,\"revision\":3,\"formats\":\"da3307f27a6cecc966c50751f4a2765013236a859980a182b9cfbcb039cf266e\",\"state\":\"0\",\"facts\":\"false\",\"after\":\"4a44dc15364204a80fe80e9039455cc1608281820fe2b24f1e5233ade6af1dd5\",\"effects\":[{\"id\":\"work:4973da62032ea72306047a1a291eb2a06d162b353c66992829676a297c5a87e5\",\"target\":\"add\",\"body\":\"YQ.MQ\",\"due\":0,\"slot\":\"YWRkOmE.bW9yZQ\"}]}" =
    trace(ported.recorded(ported.memory()), "ten", #("a", 10))
  let assert "{\"v\":2,\"revision\":3,\"formats\":\"da3307f27a6cecc966c50751f4a2765013236a859980a182b9cfbcb039cf266e\",\"state\":\"0\",\"facts\":\"false\",\"after\":null,\"effects\":[]}" =
    trace(ported.recorded(ported.memory()), "zero", #("a", 0))
  Nil
}

pub fn an_unrecorded_turn_is_insufficient_test() -> Nil {
  let #(app, s) = store(ported.memory())
  let assert Ok(#(s, _)) = runtime.submit(s, "five", app.add, #("a", 5))
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "five")
  use_rules(Rules(1, 1, 1))
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "five")
  Nil
}

pub fn integers_that_fit_test() -> Nil {
  let assert Ok(9_223_372_036_854_775_807) =
    port.bigint(9_223_372_036_854_775_807)
  let assert Ok(-9_223_372_036_854_775_808) =
    port.bigint(-9_223_372_036_854_775_808)
  let assert Error(_) = port.bigint(9_223_372_036_854_775_808)
  let assert Error(_) = port.bigint(-9_223_372_036_854_775_809)
  let assert Ok(2_147_483_647) = port.integer(2_147_483_647)
  let assert Ok(-2_147_483_648) = port.integer(-2_147_483_648)
  let assert Error(_) = port.integer(2_147_483_648)
  let assert Error(_) = port.integer(-2_147_483_649)
  Nil
}
