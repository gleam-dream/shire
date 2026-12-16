//// Test support: a projection hearing facts from two sources, the readings
//// of two meter contexts ("east" and "west"), one partition per meter. It
//// keeps, per meter, the sum heard from each, and how many it heard.

import canton.{Reaction}
import canton/contract.{type Codec, Codec, DecodeError}
import canton/storage.{type Storage}
import conformance/support/meter
import gleam/int
import gleam/string

pub type State {
  State(east: Int, west: Int, heard: Int)
}

/// The projection takes no command of anyone: it only hears.
pub type Command =
  canton.NoCommand

/// A reading heard from one of the two meters.
pub type Signal {
  FromEast(tab: String, amount: Int)
  FromWest(tab: String, amount: Int)
}

pub type Change {
  Heard(signal: Signal)
}

/// The projection refuses nothing: it has no command.
pub type Refusal =
  Nil

pub fn initial() -> State {
  State(0, 0, 0)
}

pub fn signals() -> Codec(Signal) {
  Codec(
    encode: fn(signal) {
      case signal {
        FromEast(tab, amount) -> "east|" <> tab <> "|" <> int.to_string(amount)
        FromWest(tab, amount) -> "west|" <> tab <> "|" <> int.to_string(amount)
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        [from, tab, amount] ->
          case from, int.parse(amount) {
            "east", Ok(amount) -> Ok(FromEast(tab, amount))
            "west", Ok(amount) -> Ok(FromWest(tab, amount))
            _, _ -> Error(DecodeError("not a signal: " <> text))
          }
        _ -> Error(DecodeError("not a signal: " <> text))
      }
    },
  )
}

pub fn evolve(state: State, change: Change) -> State {
  case change {
    Heard(FromEast(_, amount)) ->
      State(..state, east: state.east + amount, heard: state.heard + 1)
    Heard(FromWest(_, amount)) ->
      State(..state, west: state.west + amount, heard: state.heard + 1)
  }
}

fn react(
  _state: State,
  _at,
  signal: Signal,
) -> canton.Reaction(Signal, Change) {
  Reaction([Heard(signal)], [])
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Signal, Nil, Refusal) {
  canton.listener(
    named: contract.name("projection"),
    react:,
    evolve:,
    storage:,
    signals: signals(),
    hears: [
      canton.on_fact(
        meter.moved("east"),
        from: canton.FromBeginning,
        as_signals: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), FromEast(fact.0, fact.1))]
        },
      ),
      canton.on_fact(
        meter.moved("west"),
        from: canton.FromBeginning,
        as_signals: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), FromWest(fact.0, fact.1))]
        },
      ),
    ],
  )
}
