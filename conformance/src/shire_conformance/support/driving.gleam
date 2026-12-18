//// Test support: a system to drive: tabs, the ledger they tell, a second
//// ledger they copy to, and a picky listener of what tabs add.

import gleam/time/timestamp
import shire.{Applied}
import shire/backend.{type Backend}
import shire/contract
import shire/system.{type System}
import shire/work.{type Work}
import shire_conformance/rig.{type Rig}
import shire_conformance/support/ledger
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/picky
import shire_conformance/support/tabs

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

pub fn add(state_machine, tab: String) -> Nil {
  add_amount(state_machine, tab, 1)
}

pub fn add_amount(state_machine, tab: String, amount: Int) -> Nil {
  let send = fn(id, command) {
    assert system.send(state_machine, contract.id(id), origin.a_test(), command)
      == Applied(Nil)
  }
  send("open " <> tab, tabs.Open(tab))
  send("add " <> tab, tabs.Add(tab, amount))
}

pub fn pending(system: System(Origin), at_most: Int) -> List(Work) {
  let assert Ok(pending) = system.pending(system, at_most:)
  pending
}
