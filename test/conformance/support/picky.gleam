//// Test support: a picky listener. It takes a tab's amounts up to 50, and
//// sets a larger one heard aside for a person; sent one directly, it
//// refuses it.

import canton.{type Decision, type Reaction, Accept, Decider, Reaction, Refuse}
import canton/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import canton/storage.{type Storage}
import conformance/support/tabs
import gleam/int
import gleam/list
import gleam/string
import gleam/time/timestamp.{type Timestamp}

pub type Command {
  Take(tab: String, amount: Int)
}

/// An amount a tab added, heard.
pub type Signal {
  Heard(tab: String, amount: Int)
}

pub type Change {
  Took(Int)
}

pub type Refusal {
  TooMuch(amount: Int)
}

pub fn inbox(name: String) -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name(name),
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.tab) },
  )
  |> contract.refusing(with: refusals())
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command: Command) {
      "take|" <> command.tab <> "|" <> int.to_string(command.amount)
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["take", tab, n] ->
          case int.parse(n) {
            Ok(n) -> Ok(Take(tab, n))
            Error(Nil) -> Error(DecodeError("not a number: " <> n))
          }
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

pub fn refusals() -> Codec(Refusal) {
  Codec(
    encode: fn(refusal: Refusal) {
      "too-much|" <> int.to_string(refusal.amount)
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["too-much", n] ->
          case int.parse(n) {
            Ok(n) -> Ok(TooMuch(n))
            Error(Nil) -> Error(DecodeError("not a number: " <> n))
          }
        _ -> Error(DecodeError("not a refusal: " <> text))
      }
    },
  )
}

pub fn initial() -> List(Int) {
  []
}

pub fn signals() -> Codec(Signal) {
  Codec(
    encode: fn(signal: Signal) {
      "heard|" <> signal.tab <> "|" <> int.to_string(signal.amount)
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["heard", tab, n] ->
          case int.parse(n) {
            Ok(n) -> Ok(Heard(tab, n))
            Error(Nil) -> Error(DecodeError("not a number: " <> n))
          }
        _ -> Error(DecodeError("not a signal: " <> text))
      }
    },
  )
}

pub fn decider() -> canton.Decider(List(Int), Command, Signal, Change, Refusal) {
  Decider(decide:, react:, evolve:)
}

pub fn decide(
  _taken: List(Int),
  _at: Timestamp,
  command: Command,
) -> Decision(Signal, Change, Refusal) {
  case command.amount > 50 {
    True -> Refuse(TooMuch(command.amount))
    False -> Accept([Took(command.amount)], [])
  }
}

pub fn react(
  _taken: List(Int),
  _at: Timestamp,
  signal: Signal,
) -> Reaction(Signal, Change) {
  case signal.amount > 50 {
    True -> canton.SetAside("too much: " <> int.to_string(signal.amount))
    False -> Reaction([Took(signal.amount)], [])
  }
}

pub fn evolve(taken: List(Int), change: Change) -> List(Int) {
  let Took(amount) = change
  list.append(taken, [amount])
}

/// A picky listener named `name`, hearing `topic` from its beginning: by
/// default what the tab context `source` added (`tabs.added(source)`).
pub fn definition(
  name: String,
  topic: Topic(#(String, Int)),
  storage: Storage(List(Int), Command, Change),
) -> canton.Defined(List(Int), _, Command, Signal, Nil, Refusal) {
  listening(name, topic, canton.FromBeginning, storage)
}

/// A picky listener named `name`, hearing `topic` from where `from` says.
pub fn listening(
  name: String,
  topic: Topic(#(String, Int)),
  from: canton.Start,
  storage: Storage(List(Int), Command, Change),
) -> canton.Defined(List(Int), _, Command, Signal, Nil, Refusal) {
  canton.from_decider(
    decider: decider(),
    storage:,
    accepts: inbox(name),
    signals: signals(),
    answer: canton.no_answer,
    hears: [
      canton.on_fact(topic, from:, as_signals: fn(envelope) {
        [heard(envelope.fact)]
      }),
    ],
  )
}

/// A picky listener named `name` of `topic` that ignores every amount
/// below `below`: hearing one is no turn of its own.
pub fn ignoring(
  name: String,
  topic: Topic(#(String, Int)),
  below below: Int,
  storage storage: Storage(List(Int), Command, Change),
) -> canton.Defined(List(Int), _, Command, Signal, Nil, Refusal) {
  canton.from_decider(
    decider: decider(),
    storage:,
    accepts: inbox(name),
    signals: signals(),
    answer: canton.no_answer,
    hears: [
      canton.on_fact(
        topic,
        from: canton.FromBeginning,
        as_signals: fn(envelope) {
          let fact = envelope.fact
          case fact.1 < below {
            True -> []
            False -> [heard(fact)]
          }
        },
      ),
    ],
  )
}

fn heard(fact: #(String, Int)) -> #(contract.Partition, Signal) {
  #(contract.partition(fact.0), Heard(fact.0, fact.1))
}

/// The tabs' `added` topic of `source`, with a codec that reads no body:
/// what a listener whose decoding is broken hears.
pub fn unreadable(source: String) -> Topic(#(String, Int)) {
  let readable = tabs.added(source)
  contract.topic(
    of: contract.name(source),
    kind: contract.topic_kind(readable),
    codec: Codec(..contract.topic_codec(readable), decode: fn(text) {
      Error(DecodeError("cannot read: " <> text))
    }),
  )
}
