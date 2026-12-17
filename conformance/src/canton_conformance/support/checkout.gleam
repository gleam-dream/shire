//// Test support: a checkout as a workflow, one partition per order. It
//// asks the holds (`support/holds`) for a hold on an account, named after
//// the order, and waits five minutes for the answer. Held, it waits the
//// minutes its start gave for the payment, on the same timer: paid, it
//// confirms the hold and rests; past its deadline it gives up; and if the
//// hold expires first, the order rests expired. Once it rests, a late
//// answer of the holds or a hold's end changes nothing (a hold granted
//// late expires on its own); a start or a payment is refused.

import canton
import canton/contract.{type Codec, type Inbox, Codec, DecodeError}
import canton/storage.{type Storage}
import canton/workflow.{
  type Answering, type Next, type Run, AnswerAtRest, Keep, Rest, Wait,
}
import canton_conformance/support/holds
import gleam/int
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

pub type State {
  New
  /// Asked for the hold; once held, it waits `minutes` for the payment.
  Holding(order: String, account: String, amount: Int, minutes: Int)
  Held(order: String, account: String, amount: Int)
  Paid(amount: Int)
  Lost(refusal: holds.Refusal)
  GaveUp
  Expired
}

pub type Command {
  Start(order: String, account: String, amount: Int, minutes: Int)
  Pay(order: String)
}

/// What a checkout hears.
pub type Heard {
  /// What the holds answered.
  Answered(came: contract.Reply(holds.Answer, holds.Refusal))
  /// The hold named after the order ended before it was confirmed.
  HoldEnded
}

/// What a checkout arms: its deadline.
pub type Timer {
  GiveUp
}

pub type Refusal {
  AlreadyStarted
  Unexpected
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name("checkout"),
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.order) },
  )
  |> contract.refusing(
    with: Codec(
      encode: fn(refusal) {
        case refusal {
          AlreadyStarted -> "already-started"
          Unexpected -> "unexpected"
        }
      },
      decode: fn(text) {
        case text {
          "already-started" -> Ok(AlreadyStarted)
          "unexpected" -> Ok(Unexpected)
          _ -> Error(DecodeError("not a refusal: " <> text))
        }
      },
    ),
  )
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command) {
      case command {
        Start(order, account, amount, minutes) ->
          string.join(
            [
              "start",
              order,
              account,
              int.to_string(amount),
              int.to_string(minutes),
            ],
            "|",
          )
        Pay(order) -> "pay|" <> order
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["start", order, account, amount, minutes] ->
          case int.parse(amount), int.parse(minutes) {
            Ok(amount), Ok(minutes) ->
              Ok(Start(order, account, amount, minutes))
            _, _ -> Error(DecodeError("not a start: " <> text))
          }
        ["pay", order] -> Ok(Pay(order))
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

// The rules.

/// Wait in `state` until `minutes` after `at`, when it gives up.
fn wait(
  state: State,
  at: Timestamp,
  minutes: Int,
  effects: List(canton.Effect(Timer)),
) -> Next(State, Timer) {
  Wait(
    state,
    until: workflow.deadline(
      at: timestamp.add(at, duration.minutes(minutes)),
      fires: GiveUp,
    ),
    effects:,
  )
}

pub fn decide(
  state: State,
  at: Timestamp,
  command: Command,
) -> Result(Answering(State, Timer), Refusal) {
  case state, command {
    New, Start(order, account, amount, minutes) ->
      Ok(
        AnswerAtRest(
          wait(Holding(order, account, amount, minutes), at, 5, [
            canton.ask(holds.inbox(), holds.Place(account, order, amount)),
          ]),
        ),
      )
    _, Start(..) -> Error(AlreadyStarted)
    Held(order, account, amount), Pay(_) ->
      Ok(
        AnswerAtRest(
          Rest(Paid(amount), [
            canton.tell(holds.inbox(), holds.Confirm(account, order)),
          ]),
        ),
      )
    _, Pay(_) -> Error(Unexpected)
  }
}

pub fn react(
  state: State,
  at: Timestamp,
  heard: Heard,
) -> Result(Next(State, Timer), String) {
  Ok(case state, heard {
    Holding(order, account, amount, minutes), Answered(contract.Answered(_)) ->
      wait(Held(order, account, amount), at, minutes, [])
    Holding(..), Answered(contract.Refused(refusal)) -> Rest(Lost(refusal), [])
    Holding(..), Answered(contract.PassedOver(..)) -> Rest(GaveUp, [])
    Held(..), HoldEnded -> Rest(Expired, [])
    // A late answer or a hold's end: nothing to do (a hold granted late
    // expires on its own).
    _, _ -> Keep(state, [])
  })
}

/// The deadline come due.
pub fn fire(
  state: State,
  _at: Timestamp,
  timer: Timer,
) -> Result(Next(State, Timer), String) {
  Ok(case state, timer {
    Holding(..), GiveUp | Held(..), GiveUp -> Rest(GaveUp, [])
    _, _ -> Keep(state, [])
  })
}

pub fn initial() -> fn(contract.Partition) -> Run(State, Timer) {
  workflow.resting(fn(_) { New })
}

pub fn definition(
  storage: Storage(Run(State, Timer), Command, workflow.Moved(State, Timer)),
) -> workflow.Defined(State, Command, Timer, Nil, Refusal) {
  canton.context(
    named: contract.name("checkout"),
    storage:,
    evolve: workflow.evolve,
  )
  |> canton.accepts(inbox(), decide: workflow.deciding(decide))
  |> canton.hears(
    [
      canton.on_answer(holds.inbox(), fn(_asked, came) { Answered(came) }),
      canton.on_fact(
        holds.hold_ended(),
        from: canton.FromBeginning,
        as_heard: fn(heard) {
          let ended = heard.fact
          [#(contract.partition(ended), HoldEnded)]
        },
      ),
    ],
    react: workflow.reacting(react),
  )
  |> canton.timers(codec: timers(), fire: workflow.reacting(fire))
}
