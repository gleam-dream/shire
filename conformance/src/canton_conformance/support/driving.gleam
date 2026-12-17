//// Test support: a system to drive: tabs, the ledger they tell, a second
//// ledger they copy to, and a picky listener of what tabs add.

import canton.{Applied}
import canton/backend.{type Backend}
import canton/contract
import canton/system.{type System}
import canton/work.{type Work}
import canton_conformance/rig.{type Rig}
import canton_conformance/support/ledger
import canton_conformance/support/origin.{type Origin}
import canton_conformance/support/picky
import canton_conformance/support/tabs
import gleam/time/timestamp

pub fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

/// Tabs, the ledger they tell, a second ledger `book` they copy to, and
/// picky `a` hearing what tabs added.
pub fn plan(rig: Rig) {
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> ledger.joins(rig.storage(rig, fn(_) { [] }))
    |> ledger.joins_as("book", rig.storage(rig, fn(_) { [] }))
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, _) =
    system.add(
      plan,
      picky.definition(
        "a",
        tabs.added("tabs"),
        rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  #(plan, tabs)
}

pub fn started(rig: Rig, backend: Backend) {
  let #(plan, tabs) = plan(rig)
  let assert Ok(one) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(one, tabs)
  #(plan, one, tabs)
}

pub fn add(ctx, tab: String) -> Nil {
  add_amount(ctx, tab, 1)
}

pub fn add_amount(ctx, tab: String, amount: Int) -> Nil {
  let send = fn(id, command) {
    assert system.send(ctx, contract.id(id), origin.a_test(), command)
      == Applied(Nil)
  }
  send("open " <> tab, tabs.Open(tab))
  send("add " <> tab, tabs.Add(tab, amount))
}

pub fn pending(system: System(Origin), at_most: Int) -> List(Work) {
  let assert Ok(pending) = system.pending(system, at_most:)
  pending
}
