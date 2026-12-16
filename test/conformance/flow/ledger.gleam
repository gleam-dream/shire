//// The reference flow's ledger: it posts each order issued to its
//// customer's books (one partition per customer). The library delivers
//// each line once, not each fact: the same fact said again on another
//// line is a second delivery, so the rules hear it once by the order it
//// is about, and set the same order with another amount aside, which
//// parks it for a person (see the findings).

import canton.{type Reaction, Reaction}
import canton/contract.{type Name}
import canton/storage.{type Storage}
import conformance/flow/order
import conformance/support/codecs
import gleam/dict.{type Dict}
import gleam/int
import gleam/time/timestamp.{type Timestamp}

pub type State {
  Books(posted: Dict(String, Int))
}

/// The ledger takes no command of anyone: it only hears.
pub type Command =
  canton.NoCommand

pub type Signal {
  Post(customer: String, order: String, number: Int, amount: Int)
}

pub type Change {
  Posted(order: String, amount: Int)
}

pub fn name() -> Name {
  contract.name("ledger")
}

pub fn initial() -> State {
  Books(dict.new())
}

pub fn total(state: State) -> Int {
  dict.fold(state.posted, 0, fn(sum, _, amount) { sum + amount })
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
              Post(fact.customer, fact.order, fact.number, fact.amount),
            ),
          ]
        },
      ),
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
