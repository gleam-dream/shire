//// Test support: a checkout as a workflow, one partition per order. It
//// asks the holds (`support/holds`) for a hold on an account, named after
//// the order, and waits five minutes for the answer. Held, it waits the
//// minutes its start gave for the payment, on the same timeout: paid, it
//// confirms the hold; past its deadline it gives up; and if the hold
//// expires first, the order ends expired. After the end, a late answer
//// of the holds or a hold's end is taken with nothing to do (a hold
//// granted late expires on its own); a start, a payment or a deadline is
//// refused.

import canton
import canton/contract.{type Codec, type Inbox, Codec, DecodeError}
import canton/storage.{type Storage}
import canton/workflow.{type Next, type Run, End, Wait, Workflow}
import gleam/int
import gleam/option
import gleam/string
import gleam/time/duration
import support/holds

pub type State {
  New
  /// Asked for the hold; once held, it waits `minutes` for the payment.
  Holding(account: String, amount: Int, minutes: Int)
  Held(account: String, amount: Int)
  Paid(amount: Int)
  Lost(refusal: holds.Refusal)
  GaveUp
  Expired
}

pub type Command {
  Start(order: String, account: String, amount: Int, minutes: Int)
  /// What the holds answered.
  Answered(order: String, came: contract.Reply(holds.Answer, holds.Refusal))
  Pay(order: String)
  /// The deadline.
  GiveUp(order: String)
  /// The hold named after the order ended before it was confirmed.
  HoldEnded(order: String)
}

pub type Refusal {
  AlreadyStarted
  Unexpected
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name("checkout"),
    version: 1,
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
        Answered(order, contract.Answered(answer)) ->
          "answered|" <> order <> "|ok|" <> holds.answers().encode(answer)
        Answered(order, contract.Refused(refusal)) ->
          "answered|" <> order <> "|error|" <> holds.refusals().encode(refusal)
        Pay(order) -> "pay|" <> order
        Answered(order, contract.PassedOver(by, because)) ->
          string.join(["answered", order, "passed", by, because], "|")
        GiveUp(order) -> "give-up|" <> order
        HoldEnded(order) -> "hold-ended|" <> order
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
        ["pay", order] -> Ok(Pay(order))
        ["answered", order, "passed", by, because] ->
          Ok(Answered(order, contract.PassedOver(by, because)))
        ["give-up", order] -> Ok(GiveUp(order))
        ["hold-ended", order] -> Ok(HoldEnded(order))
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

// The rules.

pub fn flow() -> workflow.Workflow(State, Command, Refusal) {
  Workflow(initial: New, step:, after:)
}

pub fn step(
  state: State,
  command: Command,
) -> Result(Next(State, Command), Refusal) {
  case state, command {
    New, Start(order, account, amount, minutes) ->
      Ok(
        Wait(
          Holding(account, amount, minutes),
          duration.minutes(5),
          GiveUp(order),
          [canton.ask(holds.inbox(), holds.Place(account, order, amount))],
        ),
      )
    _, Start(..) -> Error(AlreadyStarted)
    Holding(account, amount, minutes), Answered(order, contract.Answered(_)) ->
      Ok(
        Wait(
          Held(account, amount),
          duration.minutes(minutes),
          GiveUp(order),
          [],
        ),
      )
    Holding(..), Answered(_, contract.Refused(refusal)) ->
      Ok(End(Lost(refusal), []))
    Holding(..), Answered(_, contract.PassedOver(..)) -> Ok(End(GaveUp, []))
    Holding(..), GiveUp(_) | Held(..), GiveUp(_) -> Ok(End(GaveUp, []))
    Held(account, amount), Pay(order) ->
      Ok(
        End(Paid(amount), [
          canton.tell(holds.inbox(), holds.Confirm(account, order)),
        ]),
      )
    Held(..), HoldEnded(_) -> Ok(End(Expired, []))
    _, _ -> Error(Unexpected)
  }
}

pub fn after(
  _state: State,
  command: Command,
) -> Result(List(canton.Effect(Command)), Refusal) {
  case command {
    Start(..) -> Error(AlreadyStarted)
    Answered(..) | HoldEnded(_) -> Ok([])
    Pay(_) | GiveUp(_) -> Error(Unexpected)
  }
}

pub fn initial() -> Run(State, Command) {
  workflow.not_started(flow())
}

pub fn definition(
  storage: Storage(Run(State, Command), Command, workflow.Moved(State, Command)),
) -> canton.Definition(Run(State, Command), Command, Nil, Refusal) {
  canton.context(
    decider: workflow.decider(flow()),
    storage:,
    accepts: inbox(),
    answer: canton.no_answer,
    hears: [
      canton.on_answer(holds.inbox(), fn(partition, _asked, came) {
        Answered(contract.partition_text(partition), came)
      }),
      canton.on_fact(holds.hold_ended(), fn(ended) {
        option.Some(HoldEnded(ended))
      }),
    ],
  )
}
