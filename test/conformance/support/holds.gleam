//// Test support: a limit with holds. An account has a limit; a hold takes
//// part of it until it is confirmed (used) or expires. One partition per
//// account. The same commands come from a surface or from an ask: placing
//// a hold answers what was placed, and an over-limit hold is refused with
//// what is available.

import canton.{type Decision, type Reaction, Accept, Decider, Reaction, Refuse}
import canton/contract.{
  type Codec, type Inbox, type Name, type Topic, Codec, DecodeError,
}
import canton/storage.{type Storage}
import gleam/dict.{type Dict}
import gleam/int
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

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

/// A hold's own expiry coming due.
pub type Signal {
  Lapse(hold: String)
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

/// What an accepted command answers whoever asked it.
pub type Answer {
  /// The hold placed, and how much it holds.
  HoldPlaced(hold: String, amount: Int)
  /// Anything else that was accepted.
  Done
}

// The contract.

pub fn name() -> Name {
  contract.name("holds")
}

pub fn inbox() -> Inbox(Command, Answer, Refusal) {
  contract.inbox(of: name(), commands: commands(), key: fn(command) {
    contract.partition(command.account)
  })
  |> contract.answering(with: answers())
  |> contract.refusing(with: refusals())
}

pub fn answers() -> Codec(Answer) {
  Codec(
    encode: fn(answer) {
      case answer {
        HoldPlaced(hold, amount) ->
          join(["hold-placed", hold, int.to_string(amount)])
        Done -> "done"
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["hold-placed", hold, amount] ->
          number(amount, fn(amount) { HoldPlaced(hold, amount) })
        ["done"] -> Ok(Done)
        _ -> Error(DecodeError("not an answer: " <> text))
      }
    },
  )
}

pub fn hold_ended() -> Topic(String) {
  contract.topic(of: name(), kind: "hold-ended", codec: text())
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

pub fn signals() -> Codec(Signal) {
  Codec(
    encode: fn(signal: Signal) { "lapse|" <> signal.hold },
    decode: fn(text) {
      case text {
        "lapse|" <> hold -> Ok(Lapse(hold))
        _ -> Error(DecodeError("not a signal: " <> text))
      }
    },
  )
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

pub fn decider() -> canton.Decider(State, Command, Signal, Change, Refusal) {
  Decider(decide:, react:, evolve:)
}

pub fn decide(
  state: State,
  at: Timestamp,
  command: Command,
) -> Decision(Signal, Change, Refusal) {
  case command {
    SetLimit(_, limit) -> Accept([LimitSet(limit)], [])
    // An account nobody can hold on: every turn on it crashes, until a
    // person passes the request over.
    Place("frozen", _, _) -> panic as "the account is frozen"
    Place(_, hold, amount) ->
      case available(state) >= amount {
        False -> Refuse(OverLimit(available(state)))
        True ->
          Accept([Placed(hold, amount)], [
            canton.arm(
              at: timestamp.add(at, duration.minutes(30)),
              signal: Lapse(hold),
            ),
          ])
      }
    Confirm(_, hold) ->
      case dict.get(state.holds, hold) {
        Ok(Held(_)) -> Accept([Confirmed(hold)], [canton.disarm(Lapse(hold))])
        _ -> Refuse(NoSuchHold)
      }
    Expire(_, hold) -> {
      let #(changes, effects) = ended(state, hold)
      Accept(changes, effects)
    }
  }
}

pub fn react(
  state: State,
  _at: Timestamp,
  signal: Signal,
) -> Reaction(Signal, Change) {
  let Lapse(hold) = signal
  let #(changes, effects) = ended(state, hold)
  Reaction(changes, effects)
}

/// A hold held ends, and the end is announced; any other changes nothing,
/// as a lapse that fires late.
fn ended(
  state: State,
  hold: String,
) -> #(List(Change), List(canton.Effect(Signal))) {
  case dict.get(state.holds, hold) {
    Ok(Held(_)) -> #([Ended(hold)], [canton.announce(hold_ended(), hold)])
    _ -> #([], [])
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

/// What an accepted command answers: the hold it placed, if any.
pub fn answer(
  _command: Command,
  _state: State,
  changes: List(Change),
) -> Answer {
  case changes {
    [Placed(hold, amount)] -> HoldPlaced(hold, amount)
    _ -> Done
  }
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Defined(State, _, Command, Signal, Answer, Refusal) {
  canton.from_decider(
    decider: decider(),
    storage:,
    accepts: inbox(),
    signals: signals(),
    answer:,
    hears: [],
  )
}
