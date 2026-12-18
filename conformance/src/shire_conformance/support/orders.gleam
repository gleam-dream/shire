//// Test support: orders, a small state machine with a partition per order that
//// asks the holds for a hold on an account. Starting an order asks for the
//// hold and arms a deadline; the answer continues it (held) or ends it
//// (refused); the deadline gives up on it. An answer that comes after the
//// order gave up changes nothing: that is the rules' business, not the
//// library's.

import gleam/int
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import shire.{type Decision, type Reaction, Accept, Reaction, Refuse}
import shire/contract.{type Codec, type Inbox, Codec, DecodeError}
import shire/storage.{type Storage}
import shire_conformance/support/holds

pub type State {
  New
  Waiting(account: String, amount: Int)
  Held(amount: Int)
  Lost(refusal: holds.Refusal)
  /// A person passed the ask over at the holds.
  PassedOver(by: String, because: String)
  GaveUp
}

pub type Command {
  /// Ask for a hold of `amount` on `account`, named after the order.
  Start(order: String, account: String, amount: Int)
}

/// What an order hears: what the holds answered.
pub type Heard {
  Answered(came: contract.Reply(holds.Answer, holds.Refusal))
}

/// What an order arms: the deadline, to stop waiting.
pub type Timer {
  GiveUp
}

pub type Change {
  Started(account: String, amount: Int)
  Got(amount: Int)
  Refused(holds.Refusal)
  WasPassedOver(by: String, because: String)
  TimedOut
}

pub type Refusal {
  AlreadyStarted
}

/// How long an order waits for its hold.
pub fn deadline() -> Duration {
  duration.minutes(5)
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name("orders"),
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.order) },
  )
  |> contract.refusing(
    with: Codec(encode: fn(_) { "already-started" }, decode: fn(text) {
      case text {
        "already-started" -> Ok(AlreadyStarted)
        _ -> Error(DecodeError("not a refusal: " <> text))
      }
    }),
  )
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command) {
      let Start(order, account, amount) = command
      string.join(["start", order, account, int.to_string(amount)], "|")
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["start", order, account, amount] ->
          case int.parse(amount) {
            Ok(amount) -> Ok(Start(order, account, amount))
            Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
          }
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

pub fn timers() -> Codec(Timer) {
  Codec(encode: fn(_) { "give-up" }, decode: fn(text) {
    case text {
      "give-up" -> Ok(GiveUp)
      _ -> Error(DecodeError("not a timer: " <> text))
    }
  })
}

pub fn decide(
  state: State,
  at: Timestamp,
  command: Command,
) -> Decision(Change, Timer, Refusal) {
  case command, state {
    Start(order, account, amount), New ->
      Accept([Started(account, amount)], [
        shire.ask(holds.inbox(), holds.Place(account, order, amount)),
        shire.arm(at: timestamp.add(at, deadline()), timer: GiveUp),
      ])
    Start(..), _ -> Refuse(AlreadyStarted)
  }
}

pub fn react(
  state: State,
  _at: Timestamp,
  heard: Heard,
) -> Reaction(Change, Timer) {
  case heard, state {
    Answered(contract.Answered(_)), Waiting(amount:, ..) ->
      Reaction([Got(amount)], [shire.disarm(GiveUp)])
    Answered(contract.Refused(refusal)), Waiting(..) ->
      Reaction([Refused(refusal)], [shire.disarm(GiveUp)])
    Answered(contract.PassedOver(by, because)), Waiting(..) ->
      Reaction([WasPassedOver(by, because)], [shire.disarm(GiveUp)])
    // Too late, or not asked: nothing changes.
    Answered(..), _ -> Reaction([], [])
  }
}

pub fn fire(
  state: State,
  _at: Timestamp,
  timer: Timer,
) -> Reaction(Change, Timer) {
  case timer, state {
    GiveUp, Waiting(..) -> Reaction([TimedOut], [])
    GiveUp, _ -> Reaction([], [])
  }
}

pub fn evolve(state: State, change: Change) -> State {
  case change, state {
    Started(account, amount), _ -> Waiting(account, amount)
    Got(amount), _ -> Held(amount)
    Refused(refusal), _ -> Lost(refusal)
    WasPassedOver(by, because), _ -> PassedOver(by, because)
    TimedOut, _ -> GaveUp
  }
}

pub fn initial() -> State {
  New
}

/// The orders, hearing what the holds answer.
pub fn definition(
  storage: Storage(State, Command, Change),
) -> shire.Defined(State, Change, Command, Timer, Nil, Refusal) {
  shire.state_machine(named: contract.name("orders"), storage:, evolve:)
  |> shire.accepts(inbox(), decide:)
  |> shire.hears(
    [shire.on_answer(holds.inbox(), fn(_asked, came) { Answered(came) })],
    react:,
  )
  |> shire.timers(codec: timers(), fire:)
}

/// The same rules, declaring no hearing for the holds' answers: asking
/// them is a defect.
pub fn deaf(
  storage: Storage(State, Command, Change),
) -> shire.Defined(State, Change, Command, Timer, Nil, Refusal) {
  shire.state_machine(named: contract.name("orders"), storage:, evolve:)
  |> shire.accepts(inbox(), decide:)
  |> shire.timers(codec: timers(), fire:)
}
