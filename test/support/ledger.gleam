//// Test support: a ledger the tabs tell. It keeps, in one partition,
//// the entries it was told, in the order they came, and refuses an entry
//// of "bad" until it has entered "welcome bad".

import canton.{Accept, Decider, Refuse}
import canton/contract.{type Codec, type Inbox, Codec, DecodeError}
import canton/storage.{type Storage}
import gleam/list
import support/codecs

pub type Change {
  Entered(String)
}

pub type Refusal {
  Unwelcome
}

fn refusals() -> Codec(Refusal) {
  Codec(encode: fn(_) { "unwelcome" }, decode: fn(text) {
    case text {
      "unwelcome" -> Ok(Unwelcome)
      _ -> Error(DecodeError("not a refusal: " <> text))
    }
  })
}

/// The inbox of the ledger the tabs tell by default.
pub fn inbox() -> Inbox(String, Nil, Refusal) {
  inbox_named("ledger")
}

/// The inbox of the ledger named `name`: every entry goes to one
/// partition.
pub fn inbox_named(name: String) -> Inbox(String, Nil, Refusal) {
  contract.inbox(
    of: contract.name(name),
    version: 3,
    commands: codecs.text(),
    key: fn(_) { contract.partition("book") },
  )
  |> contract.refusing(with: refusals())
}

pub fn decider() -> canton.Decider(List(String), String, Change, Refusal) {
  Decider(
    decide: fn(entered, entry) {
      case entry, list.contains(entered, "welcome bad") {
        "bad", False -> Refuse(Unwelcome)
        _, _ -> Accept([Entered(entry)], [])
      }
    },
    evolve: fn(entered, change) {
      let Entered(entry) = change
      list.append(entered, [entry])
    },
  )
}

/// The ledger the tabs tell by default.
pub fn definition(
  storage: Storage(List(String), String, Change),
) -> canton.Definition(List(String), String, Nil, Refusal) {
  named("ledger", storage)
}

/// A ledger named `name`.
pub fn named(
  name: String,
  storage: Storage(List(String), String, Change),
) -> canton.Definition(List(String), String, Nil, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox_named(name),
    answer: canton.no_answer,
    hears: [],
  )
}
