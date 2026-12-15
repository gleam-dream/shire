//// Test support: a counter that only hears facts. Per tab, it keeps the
//// amounts a tab context added, in the order they arrived, announces each
//// count, and arms a summary an hour after each count, replacing the one
//// before. Its rules crash on an amount of 13.

import canton.{type Decision, Accept, Decider}
import canton/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import canton/storage.{type Storage}
import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import support/tabs

pub type State {
  State(seen: List(Int), summarized: Int)
}

pub type Command {
  Count(tab: String, amount: Int)
  Summarize(tab: String)
}

pub type Change {
  Counted(Int)
  Summarized(Int)
}

/// The counter refuses nothing.
pub type Refusal {
  Never
}

pub fn inbox(name: String) -> Inbox(Command) {
  contract.inbox(
    of: contract.name(name),
    version: 1,
    codec: commands(),
    key: fn(command: Command) { contract.partition(command.tab) },
  )
}

/// How many amounts the counter named `name` has counted for a tab.
pub fn counted(name: String) -> Topic(#(String, Int)) {
  contract.topic(
    of: contract.name(name),
    kind: "counted",
    version: 1,
    codec: pair(),
    about: fn(fact: #(String, Int)) { contract.partition(fact.0) },
  )
}

fn pair() -> Codec(#(String, Int)) {
  Codec(
    encode: fn(fact: #(String, Int)) { fact.0 <> "|" <> int.to_string(fact.1) },
    decode: fn(text) {
      case string.split(text, "|") {
        [tab, n] ->
          case int.parse(n) {
            Ok(n) -> Ok(#(tab, n))
            Error(Nil) -> Error(DecodeError("not a number: " <> n))
          }
        _ -> Error(DecodeError("not a pair: " <> text))
      }
    },
  )
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command) {
      case command {
        Count(tab, amount) -> "count|" <> tab <> "|" <> int.to_string(amount)
        Summarize(tab) -> "summarize|" <> tab
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["count", tab, amount] ->
          case int.parse(amount) {
            Ok(amount) -> Ok(Count(tab, amount))
            Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
          }
        ["summarize", tab] -> Ok(Summarize(tab))
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

fn refusals() -> Codec(Refusal) {
  Codec(encode: fn(_) { "never" }, decode: fn(_) { Ok(Never) })
}

pub fn initial() -> State {
  State(seen: [], summarized: 0)
}

pub fn decider(
  name: String,
) -> canton.Decider(State, Command, Change, Refusal) {
  Decider(decide: fn(state, command) { decide(name, state, command) }, evolve:)
}

fn decide(
  name: String,
  state: State,
  command: Command,
) -> Decision(Command, Change, Refusal) {
  case command {
    Count(_, 13) -> panic as "the counter crashes on 13"
    Count(tab, amount) ->
      Accept([Counted(amount)], [
        canton.announce(counted(name), #(tab, list.length(state.seen) + 1)),
        canton.arm("summary", duration.hours(1), Summarize(tab)),
      ])
    // Nothing new since the last summary, as when the timer fires late.
    Summarize(_) ->
      case list.length(state.seen) == state.summarized {
        True -> Accept([], [])
        False -> Accept([Summarized(list.length(state.seen))], [])
      }
  }
}

pub fn evolve(state: State, change: Change) -> State {
  case change {
    Counted(amount) -> State(..state, seen: list.append(state.seen, [amount]))
    Summarized(n) -> State(..state, summarized: n)
  }
}

/// A counter named `name`, hearing what the tab context `source` added.
pub fn definition(
  name: String,
  source: String,
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Refusal) {
  definition_with_inbox(name, source, storage, inbox(name))
}

/// The same, accepting commands through `accepts`.
pub fn definition_with_inbox(
  name: String,
  source: String,
  storage: Storage(State, Command, Change),
  accepts: Inbox(Command),
) -> canton.Definition(State, Command, Refusal) {
  canton.context(
    name: contract.name(name),
    decider: decider(name),
    storage:,
    initial: initial(),
    accepts:,
    refusals: refusals(),
    hears: [
      canton.on_fact(tabs.added(source), fn(fact) { Count(fact.0, fact.1) }),
    ],
  )
}
