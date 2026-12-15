//// Test support: the ledger the tabs tell. It keeps, in one partition,
//// the names of the tabs it was told about, in the order they came.

import canton.{Accept, Decider}
import canton/contract.{type Codec, Codec}
import canton/storage.{type Storage}
import gleam/list
import support/tabs

pub type Change {
  Entered(String)
}

pub type Refusal {
  Never
}

fn refusals() -> Codec(Refusal) {
  Codec(encode: fn(_) { "never" }, decode: fn(_) { Ok(Never) })
}

pub fn decider() -> canton.Decider(List(String), String, Change, Refusal) {
  Decider(
    decide: fn(_, tab) { Accept([Entered(tab)], []) },
    evolve: fn(entered, change) {
      let Entered(tab) = change
      list.append(entered, [tab])
    },
  )
}

/// The ledger: its name and inbox are the ones the tabs' contract names.
pub fn definition(
  storage: Storage(List(String), String, Change),
) -> canton.Definition(List(String), String, Refusal) {
  canton.context(
    name: contract.name("ledger"),
    decider: decider(),
    storage:,
    initial: [],
    accepts: tabs.ledger(),
    refusals: refusals(),
    hears: [],
  )
}
