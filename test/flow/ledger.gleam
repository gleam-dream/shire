//// The reference flow's ledger: it posts each order issued to its
//// customer's books (one partition per customer). The library delivers
//// each line once, not each fact: the same fact said again on another
//// line is a second delivery, so the rules hear it once by the order it
//// is about, and refuse the same order with another amount, which parks
//// it for a person (see the findings).

import canton.{type Decision, Accept, Decider, Refuse}
import canton/contract.{type Inbox, type Name}
import canton/storage.{type Storage}
import flow/order
import gleam/dict.{type Dict}
import gleam/int
import support/rig

pub type State {
  Books(posted: Dict(String, Int))
}

pub type Command {
  Post(customer: String, order: String, number: Int, amount: Int)
}

pub type Change {
  Posted(order: String, amount: Int)
}

pub type Refusal {
  /// The same order said again with another amount.
  Changed(order: String, was: Int, now: Int)
}

pub fn name() -> Name {
  contract.name("ledger")
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: name(),
    version: 1,
    commands: rig.term(),
    key: fn(command: Command) { contract.partition(command.customer) },
  )
  |> contract.answering(with: rig.term())
  |> contract.refusing(with: rig.term())
}

pub fn initial() -> State {
  Books(dict.new())
}

pub fn total(state: State) -> Int {
  dict.fold(state.posted, 0, fn(sum, _, amount) { sum + amount })
}

pub fn decider() -> canton.Decider(State, Command, Change, Refusal) {
  Decider(decide:, evolve:)
}

fn decide(
  state: State,
  command: Command,
) -> Decision(Command, Change, Refusal) {
  let Post(_, order, _, amount) = command
  case dict.get(state.posted, order) {
    Error(Nil) -> Accept([Posted(order, amount)], [])
    Ok(was) if was == amount -> Accept([], [])
    Ok(was) -> Refuse(Changed(order, was, amount))
  }
}

fn evolve(state: State, change: Change) -> State {
  let Posted(order, amount) = change
  Books(dict.insert(state.posted, order, amount))
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Nil, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    answer: fn(_, _) { Nil },
    hears: [
      canton.on_fact(order.issued(), fn(fact: order.IssuedFact) {
        Post(fact.customer, fact.order, fact.number, fact.amount)
      }),
    ],
  )
}

pub fn describe(refusal: Refusal) -> String {
  "order "
  <> refusal.order
  <> " said again: "
  <> int.to_string(refusal.was)
  <> " then "
  <> int.to_string(refusal.now)
}
