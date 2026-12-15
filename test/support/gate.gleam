//// Test support: a gate that lets a tab's amounts through only once a
//// counter has counted for that tab. An amount that arrives first is
//// deferred until the count arrives.

import canton.{type Decision, Accept, Decider, Defer}
import canton/contract.{type Codec, type Inbox, Codec, DecodeError}
import canton/storage.{type Storage}
import gleam/int
import gleam/list
import gleam/option
import gleam/string
import support/counter
import support/tabs

pub type State {
  State(counted: Int, passed: List(Int))
}

pub type Command {
  Arrive(tab: String, amount: Int)
  Seen(tab: String, count: Int)
}

pub type Change {
  Passed(Int)
  SeenUpTo(Int)
}

pub type Refusal {
  Never
}

pub fn inbox(name: String) -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name(name),
    version: 1,
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.tab) },
  )
  |> contract.refusing(with: refusals())
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command) {
      case command {
        Arrive(tab, amount) -> "arrive|" <> tab <> "|" <> int.to_string(amount)
        Seen(tab, count) -> "seen|" <> tab <> "|" <> int.to_string(count)
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["arrive", tab, n] -> number(n, fn(n) { Arrive(tab, n) })
        ["seen", tab, n] -> number(n, fn(n) { Seen(tab, n) })
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

fn number(
  text: String,
  make: fn(Int) -> Command,
) -> Result(Command, contract.DecodeError) {
  case int.parse(text) {
    Ok(n) -> Ok(make(n))
    Error(Nil) -> Error(DecodeError("not a number: " <> text))
  }
}

fn refusals() -> Codec(Refusal) {
  Codec(encode: fn(_) { "never" }, decode: fn(_) { Ok(Never) })
}

pub fn initial() -> State {
  State(counted: 0, passed: [])
}

pub fn decider() -> canton.Decider(State, Command, Change, Refusal) {
  Decider(decide:, evolve:)
}

pub fn decide(
  state: State,
  command: Command,
) -> Decision(Command, Change, Refusal) {
  case command {
    Arrive(_, _) if state.counted == 0 -> Defer("not counted yet")
    Arrive(_, amount) -> Accept([Passed(amount)], [])
    Seen(_, count) -> Accept([SeenUpTo(count)], [])
  }
}

pub fn evolve(state: State, change: Change) -> State {
  case change {
    Passed(amount) ->
      State(..state, passed: list.append(state.passed, [amount]))
    SeenUpTo(count) -> State(..state, counted: int.max(state.counted, count))
  }
}

/// A gate named `name`, hearing what the tab context `source` added and
/// what the counter `counter_name` counted.
pub fn definition(
  name: String,
  source: String,
  counter_name: String,
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Nil, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(name),
    answer: canton.no_answer,
    hears: [
      canton.on_fact(tabs.added(source), fn(fact) {
        option.Some(Arrive(fact.0, fact.1))
      }),
      canton.on_fact(counter.counted(counter_name), fn(fact) {
        option.Some(Seen(fact.0, fact.1))
      }),
    ],
  )
}
