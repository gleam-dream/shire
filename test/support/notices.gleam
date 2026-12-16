//// Test support: notices sent through an outside mailer, one partition per
//// notice. Sending a notice calls the mailer, again if it is sent again
//// before a result came; its result says the notice
//// was sent, with the mailer's receipt, or that nobody knows whether it
//// was: what an uncertain result means is the rules' to decide, and these
//// rules record it as unsure, except for a notice whose text starts with
//// "again:", whose rules call the mailer once more, with the rest of the
//// text, under a new call. A notice sent as "hold" refuses its result
//// until it is released. The mailer cannot read the input "unreadable"
//// until a later release.

import canton.{type Decision, Accept, Decider, Refuse}
import canton/contract.{
  type Codec, type Inbox, type Outside, type Reply, Answered, Codec, DecodeError,
  Refused, Uncertain,
}
import canton/storage.{type Storage}
import gleam/string
import gleam/time/duration
import support/codecs

pub type State {
  Draft
  Sending(text: String)
  Sent(receipt: String)
  Unsure(reason: String)
  /// A person passed the call over: nobody will send it.
  Dropped(by: String, because: String)
}

pub type Command {
  Send(notice: String, text: String)
  Delivered(notice: String, came: Reply(String, contract.Uncertain))
  /// Let a notice held take its result.
  Release(notice: String)
}

pub type Change {
  Requested(text: String)
  Receipted(receipt: String)
  NotKnown(reason: String)
  PassedOver(by: String, because: String)
}

pub type Refusal {
  AlreadySent
  /// A result came for a notice held.
  Held
}

/// The mailer: it takes a text and gives back a receipt. This release
/// cannot read the input "unreadable".
pub fn mailer() -> Outside(String, String) {
  mailer_reading(fn(text) { text != "unreadable" })
}

/// The mailer as a later release reads it: every input.
pub fn later_mailer() -> Outside(String, String) {
  mailer_reading(fn(_) { True })
}

fn mailer_reading(reads: fn(String) -> Bool) -> Outside(String, String) {
  contract.outside(
    called: "mailer",
    input: Codec(encode: fn(text) { text }, decode: fn(text) {
      case reads(text) {
        True -> Ok(text)
        False -> Error(DecodeError("an unreadable input"))
      }
    }),
    output: codecs.text(),
    patience: patience(),
  )
}

/// How long one call of the mailer may take.
pub fn patience() -> duration.Duration {
  duration.minutes(5)
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name("notices"),
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.notice) },
  )
  |> contract.refusing(
    with: Codec(
      encode: fn(refusal) {
        case refusal {
          AlreadySent -> "already-sent"
          Held -> "held"
        }
      },
      decode: fn(text) {
        case text {
          "already-sent" -> Ok(AlreadySent)
          "held" -> Ok(Held)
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
        Send(notice, text) -> "send|" <> notice <> "|" <> text
        Delivered(notice, Answered(receipt)) ->
          "delivered|" <> notice <> "|ok|" <> receipt
        Delivered(notice, Refused(Uncertain(reason))) ->
          "delivered|" <> notice <> "|unsure|" <> reason
        Delivered(notice, contract.PassedOver(by, because)) ->
          "delivered|" <> notice <> "|passed|" <> by <> "|" <> because
        Release(notice) -> "release|" <> notice
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["send", notice, ..rest] -> Ok(Send(notice, string.join(rest, "|")))
        ["delivered", notice, "ok", ..rest] ->
          Ok(Delivered(notice, Answered(string.join(rest, "|"))))
        ["delivered", notice, "unsure", ..rest] ->
          Ok(Delivered(notice, Refused(Uncertain(string.join(rest, "|")))))
        ["delivered", notice, "passed", by, ..rest] ->
          Ok(Delivered(notice, contract.PassedOver(by, string.join(rest, "|"))))
        ["release", notice] -> Ok(Release(notice))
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
    Send(_, text), Draft
    | Send(_, text), Sending(..)
    | Send(_, text), Dropped(..)
    -> Accept([Requested(text)], [canton.call(mailer(), text)])
    Send(..), _ -> Refuse(AlreadySent)
    Delivered(..), Sending("hold") -> Refuse(Held)
    Release(_), Sending("hold") -> Accept([Requested("released")], [])
    Release(_), _ -> Accept([], [])
    Delivered(_, Answered(receipt)), Sending(..) ->
      Accept([Receipted(receipt)], [])
    Delivered(_, contract.PassedOver(by, because)), Sending(..) ->
      Accept([PassedOver(by, because)], [])
    // An uncertain result is the rules' to decide: these call again, under
    // a new call, when the notice asked for it.
    Delivered(_, Refused(Uncertain(_))), Sending("again:" <> text) ->
      Accept([Requested(text)], [canton.call(mailer(), text)])
    Delivered(_, Refused(Uncertain(reason))), Sending(..) ->
      Accept([NotKnown(reason)], [])
    Delivered(..), _ -> Accept([], [])
  }
}

pub fn evolve(_state: State, change: Change) -> State {
  case change {
    Requested(text) -> Sending(text)
    Receipted(receipt) -> Sent(receipt)
    NotKnown(reason) -> Unsure(reason)
    PassedOver(by, because) -> Dropped(by, because)
  }
}

pub fn initial() -> State {
  Draft
}

/// The notices, hearing the mailer's results.
pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Nil, Refusal) {
  hearing(storage, mailer())
}

/// The notices of a later release, which reads every input of the mailer.
pub fn later(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Nil, Refusal) {
  hearing(storage, later_mailer())
}

fn hearing(
  storage: Storage(State, Command, Change),
  mailer: Outside(String, String),
) -> canton.Definition(State, Command, Nil, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    answer: canton.no_answer,
    hears: [
      canton.on_result(mailer, fn(partition, _text, came) {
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
