//// Test support: a limit with holds. An account has a limit; a hold takes
//// part of it until it is confirmed (used) or expires. One partition per
//// account.

import canton.{type Decision, Accept, Decider, Refuse}
import canton/contract.{
  type Answers, type Codec, type Inbox, type Name, type Topic, Codec,
  DecodeError,
}
import canton/storage.{type Storage}
import gleam/dict.{type Dict}
import gleam/int
import gleam/string
import gleam/time/duration

pub type State {
  State(limit: Int, holds: Dict(String, Hold))
}

pub type Hold {
  Held(amount: Int)
  Used(amount: Int)
}

pub type Command {
  SetLimit(account: String, limit: Int)
  Place(account: String, hold: String, amount: Int)
  Confirm(account: String, hold: String)
  Expire(account: String, hold: String)
}

pub type Change {
  LimitSet(Int)
  Placed(String, Int)
  Confirmed(String)
  Ended(String)
}

pub type Refusal {
  OverLimit(available: Int)
  NoSuchHold
}

// The contract.

pub fn name() -> Name {
  contract.name("holds")
}

pub fn inbox() -> Inbox(Command) {
  contract.inbox(of: name(), version: 1, codec: commands(), key: fn(command) {
    contract.partition(command.account)
  })
}

pub fn placed() -> Answers(Nil, Refusal) {
  contract.answers(answer: nothing(), refusal: refusals())
}

pub fn hold_ended() -> Topic(String) {
  contract.topic(
    of: name(),
    kind: "hold-ended",
    version: 1,
    codec: text(),
    about: contract.partition,
  )
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command) {
      case command {
        SetLimit(account, limit) ->
          join(["set-limit", account, int.to_string(limit)])
        Place(account, hold, amount) ->
          join(["place", account, hold, int.to_string(amount)])
        Confirm(account, hold) -> join(["confirm", account, hold])
        Expire(account, hold) -> join(["expire", account, hold])
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["set-limit", account, limit] ->
          number(limit, fn(limit) { SetLimit(account, limit) })
        ["place", account, hold, amount] ->
          number(amount, fn(amount) { Place(account, hold, amount) })
        ["confirm", account, hold] -> Ok(Confirm(account, hold))
        ["expire", account, hold] -> Ok(Expire(account, hold))
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

pub fn refusals() -> Codec(Refusal) {
  Codec(
    encode: fn(refusal) {
      case refusal {
        OverLimit(available) -> join(["over-limit", int.to_string(available)])
        NoSuchHold -> "no-such-hold"
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["over-limit", available] -> number(available, OverLimit)
        ["no-such-hold"] -> Ok(NoSuchHold)
        _ -> Error(DecodeError("not a refusal: " <> text))
      }
    },
  )
}

fn nothing() -> Codec(Nil) {
  Codec(encode: fn(_) { "" }, decode: fn(_) { Ok(Nil) })
}

fn text() -> Codec(String) {
  Codec(encode: fn(text) { text }, decode: Ok)
}

fn join(parts: List(String)) -> String {
  string.join(parts, "|")
}

fn number(text: String, make: fn(Int) -> a) -> Result(a, contract.DecodeError) {
  case int.parse(text) {
    Ok(n) -> Ok(make(n))
    Error(Nil) -> Error(DecodeError("not a number: " <> text))
  }
}

// The rules.

pub fn initial() -> State {
  State(0, dict.new())
}

pub fn decider() -> canton.Decider(State, Command, Change, Refusal) {
  Decider(decide:, evolve:)
}

pub fn decide(
  state: State,
  command: Command,
) -> Decision(Command, Change, Refusal) {
  case command {
    SetLimit(_, limit) -> Accept([LimitSet(limit)], [])
    Place(account, hold, amount) ->
      case available(state) >= amount {
        False -> Refuse(OverLimit(available(state)))
        True ->
          Accept([Placed(hold, amount)], [
            canton.answer(placed(), Nil),
            canton.arm(
              "expire:" <> hold,
              duration.minutes(30),
              Expire(account, hold),
            ),
          ])
      }
    Confirm(_, hold) ->
      case dict.get(state.holds, hold) {
        Ok(Held(_)) ->
          Accept([Confirmed(hold)], [canton.disarm("expire:" <> hold)])
        _ -> Refuse(NoSuchHold)
      }
    Expire(_, hold) ->
      case dict.get(state.holds, hold) {
        Ok(Held(_)) ->
          Accept([Ended(hold)], [canton.announce(hold_ended(), hold)])
        // Fired late: changes nothing.
        _ -> Accept([], [])
      }
  }
}

pub fn evolve(state: State, change: Change) -> State {
  case change {
    LimitSet(limit) -> State(..state, limit:)
    Placed(hold, amount) ->
      State(..state, holds: dict.insert(state.holds, hold, Held(amount)))
    Confirmed(hold) ->
      case dict.get(state.holds, hold) {
        Ok(Held(amount)) ->
          State(..state, holds: dict.insert(state.holds, hold, Used(amount)))
        _ -> state
      }
    Ended(hold) -> State(..state, holds: dict.delete(state.holds, hold))
  }
}

/// What is left of the limit once every hold, held or used, is taken.
pub fn available(state: State) -> Int {
  dict.fold(state.holds, state.limit, fn(left, _, hold) { left - hold.amount })
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Refusal) {
  canton.context(
    name: name(),
    decider: Decider(decide:, evolve:),
    storage:,
    initial: State(0, dict.new()),
    accepts: inbox(),
    refusals: refusals(),
    hears: [],
  )
}
