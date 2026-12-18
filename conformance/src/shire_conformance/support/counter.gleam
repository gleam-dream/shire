//// Test support: a counter that hears facts. Per tab, it keeps the
//// amounts a tab state machine added, in the order they arrived, announces
//// each count, and arms a summary an hour after each count, replacing the one
//// before; anyone may ask for a summary at once. Its rules crash on an amount
//// of 13.

import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire.{type Reaction, Accept, Reaction}
import shire/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import shire/storage.{type Storage}
import shire_conformance/support/tabs

pub type State {
  State(seen: List(Int), summarized: Int)
}

/// What anyone may ask of a counter: a summary now.
pub type Command {
  Summarize(tab: String)
}

/// What the counter hears: an amount a tab added.
pub type Heard {
  Count(tab: String, amount: Int)
}

/// What the counter arms: its summary coming due.
pub type Timer {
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

pub fn timers() -> Codec(Timer) {
  Codec(
    encode: fn(timer) {
      let SummaryDue(tab) = timer
      "summarize|" <> tab
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["summarize", tab] -> Ok(SummaryDue(tab))
        _ -> Error(DecodeError("not a timer: " <> text))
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

fn decide(state: State, _at: Timestamp, command: Command) {
  let Summarize(_) = command
  Accept(summary(state), [])
}

/// A summary, unless nothing is new since the last one, as when the timer
/// fires late.
fn summary(state: State) -> List(Change) {
  case list.length(state.seen) == state.summarized {
    True -> []
    False -> [Summarized(list.length(state.seen))]
  }
}

fn count(
  name: String,
  state: State,
  at: Timestamp,
  heard: Heard,
) -> Reaction(Change, Timer) {
  case heard {
    Count(_, 13) -> panic as "the counter crashes on 13"
    Count(tab, amount) ->
      Reaction([Counted(amount)], [
        shire.announce(counted(name), #(tab, list.length(state.seen) + 1)),
        shire.arm(
          at: timestamp.add(at, duration.hours(1)),
          timer: SummaryDue(tab),
        ),
      ])
  }
}

pub fn evolve(state: State, change: Change) -> State {
  case change {
    Counted(amount) -> State(..state, seen: list.append(state.seen, [amount]))
    Summarized(n) -> State(..state, summarized: n)
  }
}

/// A counter named `name`, hearing what the tab state machine `source` added.
pub fn definition(
  name: String,
  source: String,
  storage: Storage(State, Command, Change),
) -> shire.Defined(State, Change, Command, Timer, Nil, Refusal) {
  shire.state_machine(named: contract.name(name), storage:, evolve:)
  |> shire.accepts(inbox(name), decide:)
  |> shire.hears(
    [
      shire.on_fact(
        tabs.added(source),
        from: shire.FromBeginning,
        as_heard: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), Count(fact.0, fact.1))]
        },
      ),
    ],
    react: fn(state, at, heard) { count(name, state, at, heard) },
  )
  |> shire.timers(codec: timers(), fire: fn(state, _at, _due) {
    Reaction(summary(state), [])
  })
}
