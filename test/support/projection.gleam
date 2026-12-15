//// Test support: a projection hearing facts from two sources, the readings
//// of two meter contexts ("east" and "west"), one partition per meter. It
//// keeps, per meter, the sum heard from each, and how many it heard.

import canton.{Accept, Decider}
import canton/contract.{type Codec, type Inbox, Codec, DecodeError}
import canton/storage.{type Storage}
import gleam/int
import gleam/option
import gleam/string
import support/meter

pub type State {
  State(east: Int, west: Int, heard: Int)
}

pub type Command {
  FromEast(tab: String, amount: Int)
  FromWest(tab: String, amount: Int)
}

pub type Change {
  Heard(command: Command)
}

pub type Refusal {
  Never
}

pub fn initial() -> State {
  State(0, 0, 0)
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command) {
      case command {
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
            _, _ -> Error(DecodeError("not a command: " <> text))
          }
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name("projection"),
    version: 1,
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.tab) },
  )
  |> contract.refusing(
    with: Codec(encode: fn(_) { "never" }, decode: fn(_) { Ok(Never) }),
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

pub fn decider() -> canton.Decider(State, Command, Change, Refusal) {
  Decider(decide: fn(_, command) { Accept([Heard(command)], []) }, evolve:)
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Nil, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    answer: canton.no_answer,
    hears: [
      canton.on_fact(meter.moved("east"), fn(fact) {
        option.Some(FromEast(fact.0, fact.1))
      }),
      canton.on_fact(meter.moved("west"), fn(fact) {
        option.Some(FromWest(fact.0, fact.1))
      }),
    ],
  )
}
