//// Test support: a counter that hears facts. Per tab, it keeps the
//// amounts a tab context added, in the order they arrived, announces each
//// count, and arms a summary an hour after each count, replacing the one
//// before; anyone may ask for a summary at once. Its rules crash on an
//// amount of 13.

import canton.{type Reaction, Accept, Decider, Reaction}
import canton/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import canton/storage.{type Storage}
import conformance/support/tabs
import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

pub type State {
  State(seen: List(Int), summarized: Int)
}

/// What anyone may ask of a counter: a summary now.
pub type Command {
  Summarize(tab: String)
}

/// The counter's own: an amount a tab added, heard, and its summary
/// coming due.
pub type Signal {
  Count(tab: String, amount: Int)
  SummaryDue(tab: String)
}

pub type Change {
  Counted(Int)
  Summarized(Int)
}

/// The counter refuses nothing.
pub type Refusal {
  Never
}

pub fn inbox(name: String) -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name(name),
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.tab) },
  )
  |> contract.refusing(with: refusals())
}

/// How many amounts the counter named `name` has counted for a tab.
pub fn counted(name: String) -> Topic(#(String, Int)) {
  contract.topic(of: contract.name(name), kind: "counted", codec: pair())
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
        Summarize(tab) -> "summarize|" <> tab
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["summarize", tab] -> Ok(Summarize(tab))
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

pub fn signals() -> Codec(Signal) {
  Codec(
    encode: fn(signal) {
      case signal {
        Count(tab, amount) -> "count|" <> tab <> "|" <> int.to_string(amount)
        SummaryDue(tab) -> "summarize|" <> tab
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["count", tab, amount] ->
          case int.parse(amount) {
            Ok(amount) -> Ok(Count(tab, amount))
            Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
          }
        ["summarize", tab] -> Ok(SummaryDue(tab))
        _ -> Error(DecodeError("not a signal: " <> text))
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
) -> canton.Decider(State, Command, Signal, Change, Refusal) {
  Decider(
    decide: fn(state, _at, command) {
      let Summarize(_) = command
      Accept(summary(state), [])
    },
    react: fn(state, at, signal) { react(name, state, at, signal) },
    evolve:,
  )
}

/// A summary, unless nothing is new since the last one, as when the timer
/// fires late.
fn summary(state: State) -> List(Change) {
  case list.length(state.seen) == state.summarized {
    True -> []
    False -> [Summarized(list.length(state.seen))]
  }
}

fn react(
  name: String,
  state: State,
  at: Timestamp,
  signal: Signal,
) -> Reaction(Signal, Change) {
  case signal {
    Count(_, 13) -> panic as "the counter crashes on 13"
    Count(tab, amount) ->
      Reaction([Counted(amount)], [
        canton.announce(counted(name), #(tab, list.length(state.seen) + 1)),
        canton.arm(
          at: timestamp.add(at, duration.hours(1)),
          signal: SummaryDue(tab),
        ),
      ])
    SummaryDue(_) -> Reaction(summary(state), [])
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
) -> canton.Defined(State, _, Command, Signal, Nil, Refusal) {
  canton.from_decider(
    decider: decider(name),
    storage:,
    accepts: inbox(name),
    signals: signals(),
    answer: canton.no_answer,
    hears: [
      canton.on_fact(
        tabs.added(source),
        from: canton.FromBeginning,
        as_signals: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), Count(fact.0, fact.1))]
        },
      ),
    ],
  )
}
