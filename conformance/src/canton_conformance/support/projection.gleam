//// Test support: a projection hearing facts from two sources, the readings
//// of two meter contexts ("east" and "west"), one partition per meter. It
//// keeps, per meter, the sum heard from each, and how many it heard.

import canton.{Reaction}
import canton/contract
import canton/storage.{type Storage}
import canton_conformance/support/meter

pub type State {
  State(east: Int, west: Int, heard: Int)
}

/// The projection takes no command of anyone: it only hears.
pub type Command =
  canton.NoCommand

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
) -> canton.Reaction(Change, canton.NoTimer) {
  Reaction([Heard(reading)], [])
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Defined(State, Change, Command, canton.NoTimer, Nil, Refusal) {
  canton.context(named: contract.name("projection"), storage:, evolve:)
  |> canton.hears(
    [
      canton.on_fact(
        meter.moved("east"),
        from: canton.FromBeginning,
        as_heard: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), FromEast(fact.0, fact.1))]
        },
      ),
      canton.on_fact(
        meter.moved("west"),
        from: canton.FromBeginning,
        as_heard: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), FromWest(fact.0, fact.1))]
        },
      ),
    ],
    react:,
  )
}
