//// Test support: the ledger the tabs tell. It keeps, in one partition,
//// the names of the tabs it was told about, in the order they came.

import canton.{Accept, Decider}
import canton/contract.{type Codec, type Inbox, Codec}
import canton/storage.{type Storage}
import gleam/list
import support/codecs

pub type Change {
  Entered(String)
}

pub type Refusal {
  Never
}

fn refusals() -> Codec(Refusal) {
  Codec(encode: fn(_) { "never" }, decode: fn(_) { Ok(Never) })
}

/// The ledger's inbox, which the tabs tell: every entry goes to one
/// partition.
pub fn inbox() -> Inbox(String, Nil, Refusal) {
  contract.inbox(
    of: contract.name("ledger"),
    version: 3,
    commands: codecs.text(),
    key: fn(_) { contract.partition("book") },
    answers: codecs.nothing(),
    refusals: refusals(),
  )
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

pub fn definition(
  storage: Storage(List(String), String, Change),
) -> canton.Definition(List(String), String, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    answer: codecs.no_answer,
    hears: [],
  )
}
