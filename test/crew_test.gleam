//// A rule over many rows, in memory. `crew_check` runs it on PostgreSQL,
//// where turns race.

import crew.{type Crew, type Rota}
import gleam/option.{Some}
import gleam/string
import shire/error
import shire/port.{type Memory}
import shire/runtime.{Accepted, Refused}

fn opened(cap: Int) -> #(Crew(Memory(Rota)), runtime.Store(Memory(Rota))) {
  let app = crew.new(crew.memory())
  let s = runtime.checked(runtime.memory(app.definition, crew.empty()))
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "open-a", app.open, #("a", cap))
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "open-b", app.open, #("b", cap))
  #(app, s)
}

fn staff(s: runtime.Store(Memory(Rota)), shift: String) -> Int {
  crew.staff(runtime.data(s), shift)
}

pub fn a_join_within_the_capacity_test() -> Nil {
  let #(app, s) = opened(2)
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "ann", app.join, #("a", "ann"))
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "bob", app.join, #("a", "bob"))
  let assert 2 = staff(s, "a")
  // The record holds what the decision saw: one of two places taken.
  let assert Ok(Some(audit)) = runtime.audit(s, "bob")
  assert string.contains(audit.trace, "\"state\":\"false\"")
  assert string.contains(audit.trace, "\"facts\":\"some.Mg.MQ\"")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "bob")
  Nil
}

pub fn a_refusal_is_durable_test() -> Nil {
  let #(app, s) = opened(1)
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "ann", app.join, #("a", "ann"))
  let assert Ok([_]) = runtime.ready(s, 10)
  let assert Ok(#(s, Refused("full"))) =
    runtime.submit(s, "bob", app.join, #("a", "bob"))
  // The refused join left no row and no effect: one person, one queued note.
  let assert 1 = staff(s, "a")
  let assert Ok([_]) = runtime.ready(s, 10)
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "bob")
  // A duplicate returns the same outcome, even once it would be accepted.
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "raise", app.open, #("a", 5))
  let assert Ok(#(s, Refused("full"))) =
    runtime.submit(s, "bob", app.join, #("a", "bob"))
  let assert Error(error.ReusedId) =
    runtime.submit(s, "bob", app.join, #("a", "cid"))
  // A fresh ID is decided again against the new capacity.
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "bob-again", app.join, #("a", "bob"))
  let assert 2 = staff(s, "a")
  Nil
}

pub fn lowering_the_capacity_is_refused_test() -> Nil {
  let #(app, s) = opened(2)
  let assert Ok(#(s, _)) = runtime.submit(s, "ann", app.join, #("a", "ann"))
  let assert Ok(#(s, _)) = runtime.submit(s, "bob", app.join, #("a", "bob"))
  let assert Ok(#(s, Refused("staffed"))) =
    runtime.submit(s, "shrink", app.open, #("a", 1))
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(s, "keep", app.open, #("a", 2))
  Nil
}

pub fn a_turn_over_two_roots_test() -> Nil {
  let #(app, s) = opened(1)
  let assert Ok(#(s, _)) = runtime.submit(s, "ann", app.join, #("a", "ann"))
  let assert Ok(#(s, _)) = runtime.submit(s, "bob", app.join, #("b", "bob"))
  // Leaving a is fine, arriving on a full b is not: neither row moves.
  let assert Ok(#(s, Refused("full"))) =
    runtime.submit(s, "move", app.move, #("ann", #("a", "b")))
  let assert 1 = staff(s, "a")
  let assert 1 = staff(s, "b")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "move")
  // A move that names one shift twice would write one row twice.
  let assert Ok(#(s, Refused("same shift"))) =
    runtime.submit(s, "stay", app.move, #("ann", #("a", "a")))
  let assert Ok(#(s, _)) = runtime.submit(s, "go", app.leave, #("b", "bob"))
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "move-2", app.move, #("ann", #("a", "b")))
  let assert 0 = staff(s, "a")
  let assert 1 = staff(s, "b")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "move-2")
  Nil
}

pub fn a_refused_delivery_is_consumed_test() -> Nil {
  let #(app, s) = opened(0)
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "invite", app.invite, #("a", "ann"))
  let assert Ok([ticket]) = runtime.ready(s, 10)
  let assert Ok(#(s, runtime.Recorded("join", refused))) =
    runtime.deliver(s, ticket)
  let assert Refused("full") = refused
  let assert Ok([]) = runtime.ready(s, 10)
  let assert 0 = staff(s, "a")
  let assert Ok(runtime.Reproduced) =
    runtime.replay_delivery(s, runtime.id(ticket))
  // Redelivery reuses the receipt.
  let assert Ok(#(_, runtime.Recorded("join", again))) =
    runtime.deliver(s, ticket)
  assert again == refused
  Nil
}
