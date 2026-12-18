//// What the store keeps, as an operator sees it: how many rows each of the
//// library's tables holds for each state machine (`system.watch`).

import gleam/list
import gleam/time/timestamp
import shire.{Owed}
import shire/backend.{type Backend}
import shire/contract
import shire/memory
import shire/system.{type System}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/desk.{Request}
import shire_conformance/support/origin.{type Origin}

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [scenario.of(an_operator_sees_how_many_rows_each_table_holds)]
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

// The desk: answers owed.

fn desk_on(
  rig: Rig,
  backend: Backend,
) -> #(
  System(Origin),
  system.StateMachine(
    desk.State,
    desk.Command,
    desk.Timer,
    desk.Verdict,
    Nil,
    Origin,
  ),
) {
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(desk.definition(rig.storage(rig, fn(_) { desk.initial() })))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(desk) = system.get(started, handle)
  #(started, desk)
}

fn an_operator_sees_how_many_rows_each_table_holds(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(started, desk) = desk_on(rig, backend)
  let tables = fn() {
    let assert Ok(watch) = system.watch(started)
    list.map(watch.sizes, fn(size) {
      #(contract.name_text(size.state_machine), size.table, size.rows)
    })
  }
  assert tables()
    == [
      #("desk", "partitions", 0),
      #("desk", "records", 0),
      #("desk", "outbox", 0),
      #("desk", "timers", 0),
      #("desk", "places", 0),
      #("desk", "calls", 0),
      #("desk", "owed", 0),
      #("desk", "marks", 0),
      #("desk", "edges", 0),
      #("desk", "tracks", 0),
      #("desk", "documents", 0),
    ]
  // A request: its partition, its record, its state, the lapse it arms, and
  // the answer it owes.
  assert system.send(
      desk,
      contract.id("r1"),
      origin.a_test(),
      Request("d", "t1"),
    )
    == Owed
  assert system.send(
      desk,
      contract.id("r2"),
      origin.a_test(),
      Request("e", "t1"),
    )
    == Owed
  assert tables()
    == [
      #("desk", "partitions", 2),
      #("desk", "records", 2),
      #("desk", "outbox", 0),
      #("desk", "timers", 2),
      #("desk", "places", 0),
      #("desk", "calls", 0),
      #("desk", "owed", 2),
      #("desk", "marks", 0),
      #("desk", "edges", 0),
      #("desk", "tracks", 0),
      #("desk", "documents", 2),
    ]
}
