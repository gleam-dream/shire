//// Test support: a projection hearing facts from two sources, the readings
//// of two meter state machines ("east" and "west"), one partition per meter.
//// It keeps, per meter, the sum heard from each, and how many it heard.

import shire.{Reaction}
import shire/contract
import shire/storage.{type Storage}
import shire_conformance/support/meter

pub type State {
  State(east: Int, west: Int, heard: Int)
}

/// The projection takes no command of anyone: it only hears.
pub type Command =
  shire.NoCommand

/// A reading heard from one of the two meters.
pub type Reading {
  FromEast(tab: String, amount: Int)
  FromWest(tab: String, amount: Int)
}

pub type Change {
  Heard(reading: Reading)
}

/// The projection refuses nothing: it has no command.
pub type Refusal =
  Nil

pub fn initial() -> State {
  State(0, 0, 0)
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
  reading: Reading,
) -> shire.Reaction(Change, shire.NoTimer) {
  Reaction([Heard(reading)], [])
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> shire.Defined(State, Change, Command, shire.NoTimer, Nil, Refusal) {
  shire.state_machine(named: contract.name("projection"), storage:, evolve:)
  |> shire.hears(
    [
      shire.on_fact(
        meter.moved("east"),
        from: shire.FromBeginning,
        as_heard: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), FromEast(fact.0, fact.1))]
        },
      ),
      shire.on_fact(
        meter.moved("west"),
        from: shire.FromBeginning,
        as_heard: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), FromWest(fact.0, fact.1))]
        },
      ),
    ],
    react:,
  )
}
