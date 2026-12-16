//// Test support: a checkout as a workflow, one partition per order. It
//// asks the holds (`support/holds`) for a hold on an account, named after
//// the order, and waits five minutes for the answer. Held, it waits the
//// minutes its start gave for the payment, on the same signal: paid, it
//// confirms the hold and rests; past its deadline it gives up; and if the
//// hold expires first, the order rests expired. Once it rests, a late
//// answer of the holds or a hold's end changes nothing (a hold granted
//// late expires on its own); a start or a payment is refused.

import canton
import canton/contract.{type Codec, type Inbox, Codec, DecodeError}
import canton/storage.{type Storage}
import canton/workflow.{type Next, type Run, Rest, Stay, Wait, Workflow}
import gleam/int
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import support/holds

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

pub type Signal {
  /// What the holds answered.
  Answered(came: contract.Reply(holds.Answer, holds.Refusal))
  /// The deadline.
  GiveUp
  /// The hold named after the order ended before it was confirmed.
  HoldEnded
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

pub fn signals() -> Codec(Signal) {
  Codec(
    encode: fn(signal) {
      case signal {
        Answered(contract.Answered(answer)) ->
          "answered|ok|" <> holds.answers().encode(answer)
        Answered(contract.Refused(refusal)) ->
          "answered|error|" <> holds.refusals().encode(refusal)
        Answered(contract.PassedOver(by, because)) ->
          string.join(["answered", "passed", by, because], "|")
        GiveUp -> "give-up"
        HoldEnded -> "hold-ended"
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["answered", "ok", ..rest] ->
          case holds.answers().decode(string.join(rest, "|")) {
            Ok(answer) -> Ok(Answered(contract.Answered(answer)))
            Error(error) -> Error(error)
          }
        ["answered", "error", ..rest] ->
          case holds.refusals().decode(string.join(rest, "|")) {
            Ok(refusal) -> Ok(Answered(contract.Refused(refusal)))
            Error(error) -> Error(error)
          }
        ["answered", "passed", by, because] ->
          Ok(Answered(contract.PassedOver(by, because)))
        ["give-up"] -> Ok(GiveUp)
        ["hold-ended"] -> Ok(HoldEnded)
        _ -> Error(DecodeError("not a signal: " <> text))
      }
    },
  )
}

// The rules.

pub fn flow() -> workflow.Workflow(State, Command, Signal, Refusal) {
  Workflow(initial: New, decide:, react:)
}

/// Wait in `state` until `minutes` after `at`, when it gives up.
fn wait(
  state: State,
  at: Timestamp,
  minutes: Int,
  effects: List(canton.Effect(Signal)),
) -> Next(State, Signal) {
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
) -> Result(Next(State, Signal), Refusal) {
  case state, command {
    New, Start(order, account, amount, minutes) ->
      Ok(
        wait(Holding(order, account, amount, minutes), at, 5, [
          canton.ask(holds.inbox(), holds.Place(account, order, amount)),
        ]),
      )
    _, Start(..) -> Error(AlreadyStarted)
    Held(order, account, amount), Pay(_) ->
      Ok(
        Rest(Paid(amount), [
          canton.tell(holds.inbox(), holds.Confirm(account, order)),
        ]),
      )
    _, Pay(_) -> Error(Unexpected)
  }
}

pub fn react(
  state: State,
  at: Timestamp,
  signal: Signal,
) -> Result(Next(State, Signal), String) {
  Ok(case state, signal {
    Holding(order, account, amount, minutes), Answered(contract.Answered(_)) ->
      wait(Held(order, account, amount), at, minutes, [])
    Holding(..), Answered(contract.Refused(refusal)) -> Rest(Lost(refusal), [])
    Holding(..), Answered(contract.PassedOver(..)) -> Rest(GaveUp, [])
    Holding(..), GiveUp | Held(..), GiveUp -> Rest(GaveUp, [])
    Held(..), HoldEnded -> Rest(Expired, [])
    // A late answer or a hold's end: nothing to do (a hold granted late
    // expires on its own).
    _, _ -> Stay([])
  })
}

pub fn initial() -> Run(State, Signal) {
  workflow.initial_run(flow())
}

pub fn definition(
  storage: Storage(Run(State, Signal), Command, workflow.Moved(State, Signal)),
) -> canton.Definition(Run(State, Signal), Command, Signal, Nil, Refusal) {
  canton.context(
    decider: workflow.decider(flow()),
    storage:,
    accepts: inbox(),
    signals: signals(),
    answer: canton.no_answer,
    hears: [
      canton.on_answer(holds.inbox(), fn(_partition, _asked, came) {
        Answered(came)
      }),
      canton.on_fact(
        holds.hold_ended(),
        from: canton.FromBeginning,
        as_signals: fn(heard) {
          let ended = heard.fact
          [#(contract.partition(ended), HoldEnded)]
        },
      ),
    ],
  )
}
