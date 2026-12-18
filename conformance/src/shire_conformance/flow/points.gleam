//// The reference flow's points: a customer earns a point per ten of every
//// order issued (one partition per customer); the listener added last.
//// Like the ledger, it hears each order once by its own rules.

import gleam/dict.{type Dict}
import gleam/time/timestamp.{type Timestamp}
import shire.{type Reaction, Reaction}
import shire/contract.{type Name}
import shire/storage.{type Storage}
import shire_conformance/flow/ledger
import shire_conformance/flow/order

pub type State {
  Points(by_order: Dict(String, Int))
}

/// The points take no command of anyone: they only hear.
pub type Command =
  shire.NoCommand

/// What is heard: an order issued.
pub type Heard {
  Award(customer: String, order: String, amount: Int)
}

pub type Change {
  Awarded(order: String, amount: Int)
}

pub fn name() -> Name {
  contract.name("points")
}

pub fn initial() -> State {
  Points(dict.new())
}

pub fn total(state: State) -> Int {
  dict.fold(state.by_order, 0, fn(sum, _, amount) { sum + amount / 10 })
}

fn react(
  state: State,
  _at: Timestamp,
  heard: Heard,
) -> Reaction(Change, shire.NoTimer) {
  let Award(_, order, amount) = heard
  case dict.get(state.by_order, order) {
    Error(Nil) -> Reaction([Awarded(order, amount)], [])
    Ok(was) if was == amount -> Reaction([], [])
    Ok(was) -> shire.SetAside(ledger.changed(order, was, amount))
  }
}

fn evolve(state: State, change: Change) -> State {
  let Awarded(order, amount) = change
  Points(dict.insert(state.by_order, order, amount))
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> shire.Defined(State, Change, Command, shire.NoTimer, Nil, Nil) {
  shire.state_machine(named: name(), storage:, evolve:)
  |> shire.hears(
    [
      shire.on_fact(
        order.issued(),
        from: shire.FromBeginning,
        as_heard: fn(heard) {
          let fact = heard.fact
          [
            #(
              contract.partition(fact.customer),
              Award(fact.customer, fact.order, fact.amount),
            ),
          ]
        },
      ),
    ],
    react:,
  )
}
