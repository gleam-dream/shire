//// The reference flow's points: a customer earns a point per ten of every
//// order issued (one partition per customer); the listener added last.
//// Like the ledger, it hears each order once by its own rules.

import canton.{type Reaction, Reaction}
import canton/contract.{type Name}
import canton/storage.{type Storage}
import conformance/flow/ledger
import conformance/flow/order
import conformance/support/codecs
import gleam/dict.{type Dict}
import gleam/time/timestamp.{type Timestamp}

pub type State {
  Points(by_order: Dict(String, Int))
}

/// The points take no command of anyone: they only hear.
pub type Command =
  canton.NoCommand

pub type Signal {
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
  signal: Signal,
) -> Reaction(Signal, Change) {
  let Award(_, order, amount) = signal
  case dict.get(state.by_order, order) {
    Error(Nil) -> Reaction([Awarded(order, amount)], [])
    Ok(was) if was == amount -> Reaction([], [])
    Ok(was) -> canton.SetAside(ledger.changed(order, was, amount))
  }
}

fn evolve(state: State, change: Change) -> State {
  let Awarded(order, amount) = change
  Points(dict.insert(state.by_order, order, amount))
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Defined(State, _, Command, Signal, Nil, Nil) {
  canton.listener(
    named: name(),
    react:,
    evolve:,
    storage:,
    signals: codecs.term(),
    hears: [
      canton.on_fact(
        order.issued(),
        from: canton.FromBeginning,
        as_signals: fn(heard) {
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
  )
}
