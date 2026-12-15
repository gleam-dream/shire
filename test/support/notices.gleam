//// Test support: notices sent through an outside mailer, one partition per
//// notice. Sending a notice calls the mailer, again if it is sent again
//// before a result came; its result says the notice
//// was sent, with the mailer's receipt, or that nobody knows whether it
//// was: what an uncertain result means is the rules' to decide, and these
//// rules record it as unsure.

import canton.{type Decision, Accept, Decider, Refuse}
import canton/contract.{
  type Codec, type Inbox, type Outside, Codec, DecodeError, Uncertain,
}
import canton/storage.{type Storage}
import gleam/string
import support/codecs

pub type State {
  Draft
  Sending(text: String)
  Sent(receipt: String)
  Unsure(reason: String)
}

pub type Command {
  Send(notice: String, text: String)
  Delivered(notice: String, came: Result(String, contract.Uncertain))
}

pub type Change {
  Requested(text: String)
  Receipted(receipt: String)
  NotKnown(reason: String)
}

pub type Refusal {
  AlreadySent
}

/// The mailer: it takes a text and gives back a receipt.
pub fn mailer() -> Outside(String, String) {
  contract.outside(
    called: "mailer",
    input: codecs.text(),
    output: codecs.text(),
  )
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name("notices"),
    version: 1,
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.notice) },
  )
  |> contract.refusing(
    with: Codec(encode: fn(_) { "already-sent" }, decode: fn(text) {
      case text {
        "already-sent" -> Ok(AlreadySent)
        _ -> Error(DecodeError("not a refusal: " <> text))
      }
    }),
  )
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command) {
      case command {
        Send(notice, text) -> "send|" <> notice <> "|" <> text
        Delivered(notice, Ok(receipt)) ->
          "delivered|" <> notice <> "|ok|" <> receipt
        Delivered(notice, Error(Uncertain(reason))) ->
          "delivered|" <> notice <> "|unsure|" <> reason
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["send", notice, ..rest] -> Ok(Send(notice, string.join(rest, "|")))
        ["delivered", notice, "ok", ..rest] ->
          Ok(Delivered(notice, Ok(string.join(rest, "|"))))
        ["delivered", notice, "unsure", ..rest] ->
          Ok(Delivered(notice, Error(Uncertain(string.join(rest, "|")))))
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
    // Sent again before a result came: the mailer is called again.
    Send(_, text), Draft | Send(_, text), Sending(..) ->
      Accept([Requested(text)], [canton.call(mailer(), text)])
    Send(..), _ -> Refuse(AlreadySent)
    Delivered(_, Ok(receipt)), Sending(..) -> Accept([Receipted(receipt)], [])
    Delivered(_, Error(Uncertain(reason))), Sending(..) ->
      Accept([NotKnown(reason)], [])
    Delivered(..), _ -> Accept([], [])
  }
}

pub fn evolve(_state: State, change: Change) -> State {
  case change {
    Requested(text) -> Sending(text)
    Receipted(receipt) -> Sent(receipt)
    NotKnown(reason) -> Unsure(reason)
  }
}

pub fn initial() -> State {
  Draft
}

/// The notices, hearing the mailer's results.
pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Nil, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    answer: canton.no_answer,
    hears: [
      canton.on_result(mailer(), fn(partition, _text, came) {
        Delivered(contract.partition_text(partition), came)
      }),
    ],
  )
}

/// The same rules, declaring no hearing for the mailer's results: calling
/// it is a defect.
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
