//// The reference flow's points: a customer earns a point per ten of every
//// order issued (one partition per customer); the listener added last.
//// Like the ledger, it hears each order once by its own rules.

import canton.{type Decision, Accept, Decider, Refuse}
import canton/contract.{type Inbox, type Name}
import canton/storage.{type Storage}
import flow/order
import gleam/dict.{type Dict}
import support/rig

pub type State {
  Points(by_order: Dict(String, Int))
}

pub type Command {
  Award(customer: String, order: String, amount: Int)
}

pub type Change {
  Awarded(order: String, amount: Int)
}

pub type Refusal {
  Changed(order: String, was: Int, now: Int)
}

pub fn name() -> Name {
  contract.name("points")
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
  Points(dict.new())
}

pub fn total(state: State) -> Int {
  dict.fold(state.by_order, 0, fn(sum, _, amount) { sum + amount / 10 })
}

pub fn decider() -> canton.Decider(State, Command, Change, Refusal) {
  Decider(decide:, evolve:)
}

fn decide(
  state: State,
  command: Command,
) -> Decision(Command, Change, Refusal) {
  let Award(_, order, amount) = command
  case dict.get(state.by_order, order) {
    Error(Nil) -> Accept([Awarded(order, amount)], [])
    Ok(was) if was == amount -> Accept([], [])
    Ok(was) -> Refuse(Changed(order, was, amount))
  }
}

fn evolve(state: State, change: Change) -> State {
  let Awarded(order, amount) = change
  Points(dict.insert(state.by_order, order, amount))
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
        Award(fact.customer, fact.order, fact.amount)
      }),
    ],
  )
}
