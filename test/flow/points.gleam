//// The reference flow's points: a customer earns a point per ten of every
//// order issued (one partition per customer); the listener added last.
//// Like the ledger, it hears each order once by its own rules.

import canton.{type Reaction, Accept, Decider, Reaction}
import canton/contract.{type Inbox, type Name}
import canton/storage.{type Storage}
import flow/ledger
import flow/order
import gleam/dict.{type Dict}
import gleam/option
import gleam/time/timestamp.{type Timestamp}
import support/rig

pub type State {
  Points(by_order: Dict(String, Int))
}

/// The points take no command of anyone: they only hear.
pub type Command =
  Nil

pub type Signal {
  Award(customer: String, order: String, amount: Int)
}

pub type Change {
  Awarded(order: String, amount: Int)
}

pub fn name() -> Name {
  contract.name("points")
}

pub fn inbox() -> Inbox(Command, Nil, Nil) {
  contract.inbox(of: name(), commands: contract.nothing(), key: fn(_) {
    contract.partition("")
  })
  |> contract.refusing(with: contract.nothing())
}

pub fn initial() -> State {
  Points(dict.new())
}

pub fn total(state: State) -> Int {
  dict.fold(state.by_order, 0, fn(sum, _, amount) { sum + amount / 10 })
}

pub fn decider() -> canton.Decider(State, Command, Signal, Change, Nil) {
  Decider(decide: fn(_, _, _) { Accept([], []) }, react:, evolve:)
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
) -> canton.Definition(State, Command, Signal, Nil, Nil) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    signals: rig.term(),
    answer: canton.no_answer,
    hears: [
      canton.on_fact(order.issued(), fn(fact: order.IssuedFact) {
        option.Some(#(
          contract.partition(fact.customer),
          Award(fact.customer, fact.order, fact.amount),
        ))
      }),
    ],
  )
}
