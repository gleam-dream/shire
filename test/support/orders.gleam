//// Test support: orders, a small state machine per order that asks the
//// holds for a hold on an account. Starting an order asks for the hold and
//// arms a deadline; the answer continues it (held) or ends it (refused);
//// the deadline gives up on it. An answer that comes after the order gave
//// up changes nothing: that is the rules' business, not the library's.

import canton.{type Decision, Accept, Decider, Refuse}
import canton/contract.{type Codec, type Inbox, Codec, DecodeError}
import canton/storage.{type Storage}
import gleam/int
import gleam/string
import gleam/time/duration.{type Duration}
import support/holds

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
  /// What the holds answered.
  Answered(order: String, came: contract.Reply(holds.Answer, holds.Refusal))
  /// The deadline: stop waiting.
  GiveUp(order: String)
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
    version: 1,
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
      case command {
        Start(order, account, amount) ->
          string.join(["start", order, account, int.to_string(amount)], "|")
        Answered(order, contract.Answered(answer)) ->
          "answered|" <> order <> "|ok|" <> holds.answers().encode(answer)
        Answered(order, contract.Refused(refusal)) ->
          "answered|" <> order <> "|error|" <> holds.refusals().encode(refusal)
        Answered(order, contract.PassedOver(by, because)) ->
          string.join(["answered", order, "passed", by, because], "|")
        GiveUp(order) -> "give-up|" <> order
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["start", order, account, amount] ->
          case int.parse(amount) {
            Ok(amount) -> Ok(Start(order, account, amount))
            Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
          }
        ["answered", order, "ok", ..rest] ->
          case holds.answers().decode(string.join(rest, "|")) {
            Ok(answer) -> Ok(Answered(order, contract.Answered(answer)))
            Error(error) -> Error(error)
          }
        ["answered", order, "error", ..rest] ->
          case holds.refusals().decode(string.join(rest, "|")) {
            Ok(refusal) -> Ok(Answered(order, contract.Refused(refusal)))
            Error(error) -> Error(error)
          }
        ["answered", order, "passed", by, because] ->
          Ok(Answered(order, contract.PassedOver(by, because)))
        ["give-up", order] -> Ok(GiveUp(order))
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

pub fn decider() -> canton.Decider(State, Command, Change, Refusal) {
  Decider(decide:, evolve:)
}

pub fn decide(
  state: State,
  command: Command,
) -> Decision(Command, Change, Refusal) {
  case command, state {
    Start(order, account, amount), New ->
      Accept([Started(account, amount)], [
        canton.ask(holds.inbox(), holds.Place(account, order, amount)),
        canton.arm(deadline(), GiveUp(order)),
      ])
    Start(..), _ -> Refuse(AlreadyStarted)
    Answered(order, contract.Answered(_)), Waiting(amount:, ..) ->
      Accept([Got(amount)], [canton.disarm(GiveUp(order))])
    Answered(order, contract.Refused(refusal)), Waiting(..) ->
      Accept([Refused(refusal)], [canton.disarm(GiveUp(order))])
    Answered(order, contract.PassedOver(by, because)), Waiting(..) ->
      Accept([WasPassedOver(by, because)], [canton.disarm(GiveUp(order))])
    // Too late, or not asked: nothing changes.
    Answered(..), _ -> Accept([], [])
    GiveUp(_), Waiting(..) -> Accept([TimedOut], [])
    GiveUp(_), _ -> Accept([], [])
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
) -> canton.Definition(State, Command, Nil, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    answer: canton.no_answer,
    hears: [
      canton.on_answer(holds.inbox(), fn(partition, _asked, came) {
        Answered(contract.partition_text(partition), came)
      }),
    ],
  )
}

/// The same rules, declaring no hearing for the holds' answers: asking
/// them is a defect.
pub fn deaf(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Nil, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    answer: canton.no_answer,
    hears: [],
  )
}

/// The same rules, whose hearing makes every answer a command of the order
/// "elsewhere": an answer must come back to the partition that asked.
pub fn misrouted(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Nil, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    answer: canton.no_answer,
    hears: [
      canton.on_answer(holds.inbox(), fn(_partition, _asked, came) {
        Answered("elsewhere", came)
      }),
    ],
  )
}
