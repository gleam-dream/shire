//// Test support: a gate that lets a tab's amounts through only once a
//// counter has counted for that tab. An amount that arrives first waits
//// in the gate's state until the count arrives.

import canton.{type Reaction, Reaction}
import canton/contract.{type Codec, Codec, DecodeError}
import canton/storage.{type Storage}
import conformance/support/counter
import conformance/support/tabs
import gleam/int
import gleam/list
import gleam/string
import gleam/time/timestamp.{type Timestamp}

pub type State {
  /// What the counter counted so far, the amounts let through, and those
  /// that arrived before any count, waiting for one.
  State(counted: Int, passed: List(Int), waiting: List(Int))
}

/// The gate takes no command of anyone: it only hears.
pub type Command =
  canton.NoCommand

pub type Signal {
  Arrive(tab: String, amount: Int)
  Seen(tab: String, count: Int)
}

pub type Change {
  Passed(Int)
  Waited(Int)
  SeenUpTo(Int)
}

/// The gate refuses nothing: it has no command.
pub type Refusal =
  Nil

pub fn signals() -> Codec(Signal) {
  Codec(
    encode: fn(signal) {
      case signal {
        Arrive(tab, amount) -> "arrive|" <> tab <> "|" <> int.to_string(amount)
        Seen(tab, count) -> "seen|" <> tab <> "|" <> int.to_string(count)
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["arrive", tab, n] -> number(n, fn(n) { Arrive(tab, n) })
        ["seen", tab, n] -> number(n, fn(n) { Seen(tab, n) })
        _ -> Error(DecodeError("not a signal: " <> text))
      }
    },
  )
}

fn number(
  text: String,
  make: fn(Int) -> Signal,
) -> Result(Signal, contract.DecodeError) {
  case int.parse(text) {
    Ok(n) -> Ok(make(n))
    Error(Nil) -> Error(DecodeError("not a number: " <> text))
  }
}

pub fn initial() -> State {
  State(counted: 0, passed: [], waiting: [])
}

pub fn react(
  state: State,
  _at: Timestamp,
  signal: Signal,
) -> Reaction(Signal, Change) {
  case signal {
    // Not counted yet: it waits in the state for the count.
    Arrive(_, amount) if state.counted == 0 -> Reaction([Waited(amount)], [])
    Arrive(_, amount) -> Reaction([Passed(amount)], [])
    Seen(_, count) -> Reaction([SeenUpTo(count)], [])
  }
}

pub fn evolve(state: State, change: Change) -> State {
  case change {
    Passed(amount) ->
      State(..state, passed: list.append(state.passed, [amount]))
    Waited(amount) ->
      State(..state, waiting: list.append(state.waiting, [amount]))
    // Counted: what waited passes.
    SeenUpTo(count) ->
      State(
        counted: int.max(state.counted, count),
        passed: list.append(state.passed, state.waiting),
        waiting: [],
      )
  }
}

/// A gate named `name`, hearing what the tab context `source` added and
/// what the counter `counter_name` counted.
pub fn definition(
  name: String,
  source: String,
  counter_name: String,
  storage: Storage(State, Command, Change),
) -> canton.Defined(State, _, Command, Signal, Nil, Refusal) {
  canton.listener(
    named: contract.name(name),
    react:,
    evolve:,
    storage:,
    signals: signals(),
    hears: [
      canton.on_fact(
        tabs.added(source),
        from: canton.FromBeginning,
        as_signals: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), Arrive(fact.0, fact.1))]
        },
      ),
      canton.on_fact(
        counter.counted(counter_name),
        from: canton.FromBeginning,
        as_signals: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), Seen(fact.0, fact.1))]
        },
      ),
    ],
  )
}
