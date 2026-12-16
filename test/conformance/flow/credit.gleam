//// The reference flow's credit: a customer's limit (one partition per
//// customer). A hold counts an order's amount against it until it is
//// confirmed (used), released, expired, or taken back when the limit is
//// lowered (the newest first); an ended hold is announced, so its holder
//// hears it. A person's retry takes the amount at once (held and used).
//// Used credit is given back only by a restore.

import canton.{
  type Decision, type Effect, type Reaction, Accept, Decider, Reaction, Refuse,
}
import canton/contract.{type Inbox, type Name, type Topic}
import canton/storage.{type Storage}
import conformance/support/codecs
import gleam/int
import gleam/list
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}

pub type Status {
  Held
  Used
  Released
  Expired
  Revoked(why: String)
  Restored
}

pub type Hold {
  Hold(order: String, amount: Int, status: Status)
}

/// A customer's line: its limit, and every hold ever placed, the newest
/// first.
pub type State {
  State(limit: Int, holds: List(Hold))
}

pub type Command {
  SetLimit(customer: String, limit: Int)
  /// Hold `amount` for `order` (an ask).
  Place(customer: String, order: String, amount: Int)
  /// The order's hold is used (an ask).
  Confirm(customer: String, order: String)
  /// Hold and use at once: a person's retry (an ask).
  Take(customer: String, order: String, amount: Int)
  /// Let a held hold go (never refused).
  Release(customer: String, order: String)
  /// Give used credit back (never refused).
  Restore(customer: String, order: String)
}

pub type Signal {
  /// The hold's time is up (its timer).
  Expire(customer: String, order: String)
}

pub type Change {
  LimitSet(Int)
  Placed(order: String, amount: Int)
  Became(order: String, status: Status)
}

pub type Refusal {
  NotEnough(available: Int, wanted: Int)
  NoHold
}

/// A hold of `order`'s that ended before it was used, and why.
pub type Ended {
  Ended(customer: String, order: String, why: String)
}

pub fn name() -> Name {
  contract.name("credit")
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(of: name(), commands: codecs.term(), key: fn(command: Command) {
    contract.partition(command.customer)
  })
  |> contract.refusing(with: codecs.term())
}

pub fn ended() -> Topic(Ended) {
  contract.topic(of: name(), kind: "hold-ended", codec: codecs.term())
}

pub fn initial() -> State {
  State(0, [])
}

pub fn used(state: State) -> Int {
  sum(state, fn(status) { status == Used })
}

pub fn held(state: State) -> Int {
  sum(state, fn(status) { status == Held })
}

pub fn available(state: State) -> Int {
  state.limit - used(state) - held(state)
}

fn sum(state: State, counts: fn(Status) -> Bool) -> Int {
  list.fold(state.holds, 0, fn(total, hold) {
    case counts(hold.status) {
      True -> total + hold.amount
      False -> total
    }
  })
}

pub fn hold_of(state: State, order: String) -> Result(Hold, Nil) {
  list.find(state.holds, fn(hold) { hold.order == order })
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
    SetLimit(customer, limit) -> {
      let #(changes, effects) = take_back(state, customer, limit)
      Accept([LimitSet(limit), ..changes], effects)
    }
    Place(customer, order, amount) ->
      case hold_of(state, order) {
        Ok(Hold(status: Held, ..)) -> Accept([], [])
        _ ->
          case available(state) >= amount {
            True ->
              Accept([Placed(order, amount)], [
                canton.arm(
                  at: timestamp.add(at, hold_for),
                  signal: Expire(customer, order),
                ),
              ])
            False -> Refuse(NotEnough(available(state), amount))
          }
      }
    Confirm(customer, order) ->
      case hold_of(state, order) {
        Ok(Hold(status: Held, ..)) ->
          Accept([Became(order, Used)], [canton.disarm(Expire(customer, order))])
        Ok(Hold(status: Used, ..)) -> Accept([], [])
        _ -> Refuse(NoHold)
      }
    Take(customer, order, amount) ->
      case hold_of(state, order) {
        Ok(Hold(status: Used, ..)) -> Accept([], [])
        Ok(Hold(status: Held, ..)) ->
          Accept([Became(order, Used)], [canton.disarm(Expire(customer, order))])
        _ ->
          case available(state) >= amount {
            True -> Accept([Placed(order, amount), Became(order, Used)], [])
            False -> Refuse(NotEnough(available(state), amount))
          }
      }
    Release(customer, order) ->
      case hold_of(state, order) {
        Ok(Hold(status: Held, ..)) ->
          Accept([Became(order, Released)], [
            canton.disarm(Expire(customer, order)),
          ])
        _ -> Accept([], [])
      }
    Restore(customer, order) ->
      case hold_of(state, order) {
        Ok(Hold(status: Used, ..)) -> Accept([Became(order, Restored)], [])
        Ok(Hold(status: Held, ..)) ->
          Accept([Became(order, Released)], [
            canton.disarm(Expire(customer, order)),
          ])
        _ -> Accept([], [])
      }
  }
}

fn react(
  state: State,
  _at: Timestamp,
  signal: Signal,
) -> Reaction(Signal, Change) {
  let Expire(customer, order) = signal
  case hold_of(state, order) {
    Ok(Hold(status: Held, ..)) ->
      Reaction([Became(order, Expired)], [
        canton.announce(ended(), Ended(customer, order, "a hold expired")),
      ])
    // Fired late: changes nothing.
    _ -> Reaction([], [])
  }
}

/// The holds a limit no longer covers, taken back the newest first, each
/// announced to its holder.
fn take_back(
  state: State,
  customer: String,
  limit: Int,
) -> #(List(Change), List(Effect(Signal))) {
  let why = "limit lowered to " <> int.to_string(limit)
  list.fold(state.holds, #([], [], used(state) + held(state)), fn(acc, hold) {
    let #(changes, effects, total) = acc
    case total > limit && hold.status == Held {
      False -> acc
      True -> #(
        [Became(hold.order, Revoked(why)), ..changes],
        [
          canton.announce(ended(), Ended(customer, hold.order, why)),
          canton.disarm(Expire(customer, hold.order)),
          ..effects
        ],
        total - hold.amount,
      )
    }
  })
  |> fn(acc) { #(list.reverse(acc.0), list.reverse(acc.1)) }
}

pub fn evolve(state: State, change: Change) -> State {
  case change {
    LimitSet(limit) -> State(..state, limit:)
    Placed(order, amount) ->
      State(..state, holds: [
        Hold(order, amount, Held),
        ..list.filter(state.holds, fn(hold) { hold.order != order })
      ])
    Became(order, status) ->
      State(
        ..state,
        holds: list.map(state.holds, fn(hold) {
          case hold.order == order {
            True -> Hold(..hold, status:)
            False -> hold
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
    NotEnough(available, wanted) ->
      "not enough credit: "
      <> int.to_string(available)
      <> " available, "
      <> int.to_string(wanted)
      <> " wanted"
    NoHold -> "no hold"
  }
}
