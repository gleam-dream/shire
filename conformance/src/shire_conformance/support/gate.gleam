//// Test support: a gate that lets a tab's amounts through only once a
//// counter has counted for that tab. An amount that arrives first waits
//// in the gate's state until the count arrives.

import gleam/int
import gleam/list
import gleam/time/timestamp.{type Timestamp}
import shire.{type Reaction, Reaction}
import shire/contract
import shire/storage.{type Storage}
import shire_conformance/support/counter
import shire_conformance/support/tabs

pub type State {
  /// What the counter counted so far, the amounts let through, and those
  /// that arrived before any count, waiting for one.
  State(counted: Int, passed: List(Int), waiting: List(Int))
}

/// The gate takes no command of anyone: it only hears.
pub type Command =
  shire.NoCommand

/// What the gate hears.
pub type Heard {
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

pub fn initial() -> State {
  State(counted: 0, passed: [], waiting: [])
}

pub fn react(
  state: State,
  _at: Timestamp,
  heard: Heard,
) -> Reaction(Change, shire.NoTimer) {
  case heard {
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

/// A gate named `name`, hearing what the tab state machine `source` added and
/// what the counter `counter_name` counted.
pub fn definition(
  name: String,
  source: String,
  counter_name: String,
  storage: Storage(State, Command, Change),
) -> shire.Defined(State, Change, Command, shire.NoTimer, Nil, Refusal) {
  shire.state_machine(named: contract.name(name), storage:, evolve:)
  |> shire.hears(
    [
      shire.on_fact(
        tabs.added(source),
        from: shire.FromBeginning,
        as_heard: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), Arrive(fact.0, fact.1))]
        },
      ),
      shire.on_fact(
        counter.counted(counter_name),
        from: shire.FromBeginning,
        as_heard: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), Seen(fact.0, fact.1))]
        },
      ),
    ],
    react:,
  )
}
