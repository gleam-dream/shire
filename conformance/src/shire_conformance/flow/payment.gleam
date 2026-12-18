//// The reference flow's payment: a customer's method (one partition per
//// customer). A hold authorizes a charge for an order until it is
//// confirmed (captured), released, or expires; a method declined takes
//// back every charge it held, announced to each holder, and refuses new
//// ones until it is honoured again. Captured money is given back only by
//// a refund.

import gleam/list
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import shire.{type Decision, type Reaction, Accept, Reaction, Refuse}
import shire/contract.{type Inbox, type Name, type Topic}
import shire/storage.{type Storage}
import shire_conformance/support/codecs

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

pub type Timer {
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

fn decide(
  hold_for: Duration,
  state: State,
  at: Timestamp,
  command: Command,
) -> Decision(Change, Timer, Refusal) {
  case command {
    Place(customer, order, amount) ->
      case charge_of(state, order), state.declined {
        Ok(Charge(status: Held, ..)), _ -> Accept([], [])
        _, True -> Refuse(MethodDeclined)
        _, False ->
          Accept([Placed(order, amount)], [
            shire.arm(
              at: timestamp.add(at, hold_for),
              timer: Expire(customer, order),
            ),
          ])
      }
    Confirm(customer, order) ->
      case charge_of(state, order) {
        Ok(Charge(status: Held, ..)) ->
          Accept([Became(order, Captured)], [
            shire.disarm(Expire(customer, order)),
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
            shire.disarm(Expire(customer, order)),
          ])
        _, False -> Accept([Placed(order, amount), Became(order, Captured)], [])
      }
    Release(customer, order) ->
      case charge_of(state, order) {
        Ok(Charge(status: Held, ..)) ->
          Accept([Became(order, Released)], [
            shire.disarm(Expire(customer, order)),
          ])
        _ -> Accept([], [])
      }
    Refund(customer, order) ->
      case charge_of(state, order) {
        Ok(Charge(status: Captured, ..)) ->
          Accept([Became(order, Refunded)], [])
        Ok(Charge(status: Held, ..)) ->
          Accept([Became(order, Released)], [
            shire.disarm(Expire(customer, order)),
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
            shire.announce(ended(), Ended(customer, charge.order, why)),
            shire.disarm(Expire(customer, charge.order)),
          ]
        }),
      )
    }
    HonourMethod(_) -> Accept([Declined(False)], [])
  }
}

fn fire(state: State, _at: Timestamp, timer: Timer) -> Reaction(Change, Timer) {
  let Expire(customer, order) = timer
  case charge_of(state, order) {
    Ok(Charge(status: Held, ..)) ->
      Reaction([Became(order, Expired)], [
        shire.announce(ended(), Ended(customer, order, "a hold expired")),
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
) -> shire.Defined(State, Change, Command, Timer, Nil, Refusal) {
  shire.state_machine(named: name(), storage:, evolve:)
  |> shire.accepts(inbox(), decide: fn(state, at, command) {
    decide(hold_for, state, at, command)
  })
  |> shire.timers(codec: codecs.term(), fire:)
}

pub fn describe(refusal: Refusal) -> String {
  case refusal {
    MethodDeclined -> "the method is declined"
    NoCharge -> "no charge held"
  }
}
