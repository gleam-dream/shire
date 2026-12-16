//// The reference flow's payment: a customer's method (one partition per
//// customer). A hold authorizes a charge for an order until it is
//// confirmed (captured), released, or expires; a method declined takes
//// back every charge it held, announced to each holder, and refuses new
//// ones until it is honoured again. Captured money is given back only by
//// a refund.

import canton.{type Decision, type Reaction, Accept, Decider, Reaction, Refuse}
import canton/contract.{type Inbox, type Name, type Topic}
import canton/storage.{type Storage}
import conformance/support/codecs
import gleam/list
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}

pub type Status {
  Held
  Captured
  Released
  Expired
  Revoked(why: String)
  Refunded
}

pub type Charge {
  Charge(order: String, amount: Int, status: Status)
}

pub type State {
  State(declined: Bool, charges: List(Charge))
}

pub type Command {
  /// Authorize `amount` for `order` (an ask).
  Place(customer: String, order: String, amount: Int)
  /// Capture the order's charge (an ask).
  Confirm(customer: String, order: String)
  /// Authorize and capture at once: a person's retry (an ask).
  Take(customer: String, order: String, amount: Int)
  Release(customer: String, order: String)
  Refund(customer: String, order: String)
  DeclineMethod(customer: String)
  HonourMethod(customer: String)
}

pub type Signal {
  /// The charge's time is up (its timer).
  Expire(customer: String, order: String)
}

pub type Change {
  Declined(Bool)
  Placed(order: String, amount: Int)
  Became(order: String, status: Status)
}

pub type Refusal {
  MethodDeclined
  NoCharge
}

pub type Ended {
  Ended(customer: String, order: String, why: String)
}

pub fn name() -> Name {
  contract.name("payment")
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(of: name(), commands: codecs.term(), key: fn(command: Command) {
    contract.partition(command.customer)
  })
  |> contract.refusing(with: codecs.term())
}

pub fn ended() -> Topic(Ended) {
  contract.topic(of: name(), kind: "charge-ended", codec: codecs.term())
}

pub fn initial() -> State {
  State(False, [])
}

/// What the customer was charged, net of refunds.
pub fn charged(state: State) -> Int {
  list.fold(state.charges, 0, fn(total, charge) {
    case charge.status {
      Captured -> total + charge.amount
      _ -> total
    }
  })
}

pub fn charge_of(state: State, order: String) -> Result(Charge, Nil) {
  list.find(state.charges, fn(charge) { charge.order == order })
}

pub fn decider(
  hold_for: Duration,
) -> canton.Decider(State, Command, Signal, Change, Refusal) {
  Decider(
    decide: fn(state, at, command) { decide(hold_for, state, at, command) },
    react:,
    evolve:,
  )
}

fn decide(
  hold_for: Duration,
  state: State,
  at: Timestamp,
  command: Command,
) -> Decision(Signal, Change, Refusal) {
  case command {
    Place(customer, order, amount) ->
      case charge_of(state, order), state.declined {
        Ok(Charge(status: Held, ..)), _ -> Accept([], [])
        _, True -> Refuse(MethodDeclined)
        _, False ->
          Accept([Placed(order, amount)], [
            canton.arm(
              at: timestamp.add(at, hold_for),
              signal: Expire(customer, order),
            ),
          ])
      }
    Confirm(customer, order) ->
      case charge_of(state, order) {
        Ok(Charge(status: Held, ..)) ->
          Accept([Became(order, Captured)], [
            canton.disarm(Expire(customer, order)),
          ])
        Ok(Charge(status: Captured, ..)) -> Accept([], [])
        _ -> Refuse(NoCharge)
      }
    Take(customer, order, amount) ->
      case charge_of(state, order), state.declined {
        Ok(Charge(status: Captured, ..)), _ -> Accept([], [])
        _, True -> Refuse(MethodDeclined)
        Ok(Charge(status: Held, ..)), False ->
          Accept([Became(order, Captured)], [
            canton.disarm(Expire(customer, order)),
          ])
        _, False -> Accept([Placed(order, amount), Became(order, Captured)], [])
      }
    Release(customer, order) ->
      case charge_of(state, order) {
        Ok(Charge(status: Held, ..)) ->
          Accept([Became(order, Released)], [
            canton.disarm(Expire(customer, order)),
          ])
        _ -> Accept([], [])
      }
    Refund(customer, order) ->
      case charge_of(state, order) {
        Ok(Charge(status: Captured, ..)) ->
          Accept([Became(order, Refunded)], [])
        Ok(Charge(status: Held, ..)) ->
          Accept([Became(order, Released)], [
            canton.disarm(Expire(customer, order)),
          ])
        _ -> Accept([], [])
      }
    DeclineMethod(customer) -> {
      let why = "the method was declined"
      let held =
        list.filter(state.charges, fn(charge) { charge.status == Held })
        |> list.reverse
      Accept(
        [
          Declined(True),
          ..list.map(held, fn(charge) { Became(charge.order, Revoked(why)) })
        ],
        list.flat_map(held, fn(charge) {
          [
            canton.announce(ended(), Ended(customer, charge.order, why)),
            canton.disarm(Expire(customer, charge.order)),
          ]
        }),
      )
    }
    HonourMethod(_) -> Accept([Declined(False)], [])
  }
}

fn react(
  state: State,
  _at: Timestamp,
  signal: Signal,
) -> Reaction(Signal, Change) {
  let Expire(customer, order) = signal
  case charge_of(state, order) {
    Ok(Charge(status: Held, ..)) ->
      Reaction([Became(order, Expired)], [
        canton.announce(ended(), Ended(customer, order, "a hold expired")),
      ])
    _ -> Reaction([], [])
  }
}

pub fn evolve(state: State, change: Change) -> State {
  case change {
    Declined(declined) -> State(..state, declined:)
    Placed(order, amount) ->
      State(..state, charges: [
        Charge(order, amount, Held),
        ..list.filter(state.charges, fn(charge) { charge.order != order })
      ])
    Became(order, status) ->
      State(
        ..state,
        charges: list.map(state.charges, fn(charge) {
          case charge.order == order {
            True -> Charge(..charge, status:)
            False -> charge
          }
        }),
      )
  }
}

pub fn definition(
  hold_for: Duration,
  storage: Storage(State, Command, Change),
) -> canton.Defined(State, _, Command, Signal, Nil, Refusal) {
  canton.from_decider(
    decider: decider(hold_for),
    storage:,
    accepts: inbox(),
    signals: codecs.term(),
    answer: canton.no_answer,
    hears: [],
  )
}

pub fn describe(refusal: Refusal) -> String {
  case refusal {
    MethodDeclined -> "the method is declined"
    NoCharge -> "no charge held"
  }
}
