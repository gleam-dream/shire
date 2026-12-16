//// The reference flow's ledger: it posts each order issued to its
//// customer's books (one partition per customer). The library delivers
//// each line once, not each fact: the same fact said again on another
//// line is a second delivery, so the rules hear it once by the order it
//// is about, and set the same order with another amount aside, which
//// parks it for a person (see the findings).

import canton.{type Reaction, Accept, Decider, Reaction}
import canton/contract.{type Inbox, type Name}
import canton/storage.{type Storage}
import flow/order
import gleam/dict.{type Dict}
import gleam/int
import gleam/option
import gleam/time/timestamp.{type Timestamp}
import support/rig

pub type State {
  Books(posted: Dict(String, Int))
}

/// The ledger takes no command of anyone: it only hears.
pub type Command =
  Nil

pub type Signal {
  Post(customer: String, order: String, number: Int, amount: Int)
}

pub type Change {
  Posted(order: String, amount: Int)
}

pub fn name() -> Name {
  contract.name("ledger")
}

pub fn inbox() -> Inbox(Command, Nil, Nil) {
  contract.inbox(of: name(), commands: contract.nothing(), key: fn(_) {
    contract.partition("")
  })
  |> contract.refusing(with: contract.nothing())
}

pub fn initial() -> State {
  Books(dict.new())
}

pub fn total(state: State) -> Int {
  dict.fold(state.posted, 0, fn(sum, _, amount) { sum + amount })
}

pub fn decider() -> canton.Decider(State, Command, Signal, Change, Nil) {
  Decider(decide: fn(_, _, _) { Accept([], []) }, react:, evolve:)
}

fn react(
  state: State,
  _at: Timestamp,
  signal: Signal,
) -> Reaction(Signal, Change) {
  let Post(_, order, _, amount) = signal
  case dict.get(state.posted, order) {
    Error(Nil) -> Reaction([Posted(order, amount)], [])
    Ok(was) if was == amount -> Reaction([], [])
    // The same order said again with another amount.
    Ok(was) -> canton.SetAside(changed(order, was, amount))
  }
}

fn evolve(state: State, change: Change) -> State {
  let Posted(order, amount) = change
  Books(dict.insert(state.posted, order, amount))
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
          Post(fact.customer, fact.order, fact.number, fact.amount),
        ))
      }),
    ],
  )
}

/// Why the ledger's rules set aside an order said again with another
/// amount.
pub fn changed(order: String, was: Int, now: Int) -> String {
  "order "
  <> order
  <> " said again: "
  <> int.to_string(was)
  <> " then "
  <> int.to_string(now)
}
