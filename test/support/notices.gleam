//// Test support: notices sent through an outside mailer, one partition per
//// notice. Sending a notice calls the mailer, again if it is sent again
//// before a result came; its result says the notice
//// was sent, with the mailer's receipt, or that nobody knows whether it
//// was: what an uncertain result means is the rules' to decide, and these
//// rules record it as unsure, except for a notice whose text starts with
//// "again:", whose rules call the mailer once more, with the rest of the
//// text, under a new call. The rules of a notice sent as "hold" set its
//// result aside for a person until it is released. The mailer cannot read the input
//// "unreadable" until a later release.

import canton.{type Decision, type Reaction, Accept, Decider, Reaction, Refuse}
import canton/contract.{
  type Codec, type Inbox, type NotDone, type Outside, type Reply, Answered,
  Codec, DecodeError, Failed, Refused, Uncertain,
}
import canton/storage.{type Storage}
import gleam/int
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import support/codecs

pub type State {
  Draft
  Sending(text: String)
  Sent(receipt: String)
  Unsure(reason: String)
  /// The mailer certainly did not send it, for this reason.
  Bounced(reason: String)
  /// A person passed the call over: nobody will send it.
  Dropped(by: String, because: String)
}

pub type Command {
  Send(notice: String, text: String)
  /// Let a notice held take its result.
  Release(notice: String)
}

/// The mailer's result for the text `text`: a notice sent again calls
/// again, and the results of its calls come in the order they finish.
pub type Signal {
  Delivered(text: String, came: Reply(String, NotDone(String)))
}

pub type Change {
  Requested(text: String)
  Receipted(receipt: String)
  NotKnown(reason: String)
  Failing(reason: String)
  PassedOver(by: String, because: String)
}

pub type Refusal {
  AlreadySent
}

/// The mailer: it takes a text and gives back a receipt. This release
/// cannot read the input "unreadable".
pub fn mailer() -> Outside(String, String, String) {
  mailer_reading(fn(text) { text != "unreadable" })
}

/// The mailer as a later release reads it: every input.
pub fn later_mailer() -> Outside(String, String, String) {
  mailer_reading(fn(_) { True })
}

fn mailer_reading(
  reads: fn(String) -> Bool,
) -> Outside(String, String, String) {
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
  |> contract.failing(with: codecs.text())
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
        }
      },
      decode: fn(text) {
        case text {
          "already-sent" -> Ok(AlreadySent)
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
        Release(notice) -> "release|" <> notice
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["send", notice, ..rest] -> Ok(Send(notice, string.join(rest, "|")))
        ["release", notice] -> Ok(Release(notice))
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

/// The codec of the mailer's results, which are never armed.
pub fn signals() -> Codec(Signal) {
  Codec(
    encode: fn(signal) {
      let Delivered(text, came) = signal
      int.to_string(string.length(text))
      <> ":"
      <> text
      <> case came {
        Answered(receipt) -> "ok|" <> receipt
        Refused(Uncertain(reason)) -> "unsure|" <> reason
        Refused(Failed(reason)) -> "failed|" <> reason
        contract.PassedOver(by, because) -> "passed|" <> by <> "|" <> because
      }
    },
    decode: fn(written) {
      let not_one = Error(DecodeError("not a signal: " <> written))
      case string.split_once(written, ":") {
        Error(Nil) -> not_one
        Ok(#(length, rest)) ->
          case int.parse(length) {
            Error(Nil) -> not_one
            Ok(length) -> {
              let text = string.slice(rest, 0, length)
              let came = case
                string.split(string.drop_start(rest, length), "|")
              {
                ["ok", ..rest] -> Ok(Answered(string.join(rest, "|")))
                ["unsure", ..rest] ->
                  Ok(Refused(Uncertain(string.join(rest, "|"))))
                ["failed", ..rest] ->
                  Ok(Refused(Failed(string.join(rest, "|"))))
                ["passed", by, ..rest] ->
                  Ok(contract.PassedOver(by, string.join(rest, "|")))
                _ -> Error(Nil)
              }
              case came {
                Ok(came) -> Ok(Delivered(text, came))
                Error(Nil) -> not_one
              }
            }
          }
      }
    },
  )
}

pub fn decider() -> canton.Decider(State, Command, Signal, Change, Refusal) {
  Decider(decide:, react:, evolve:)
}

pub fn decide(
  state: State,
  _at: Timestamp,
  command: Command,
) -> Decision(Signal, Change, Refusal) {
  case command, state {
    // Sent again before a result came: the mailer is called again.
    Send(_, text), Draft
    | Send(_, text), Sending(..)
    | Send(_, text), Dropped(..)
    -> Accept([Requested(text)], [canton.call(mailer(), text)])
    Send(..), _ -> Refuse(AlreadySent)
    Release(_), Sending("hold") -> Accept([Requested("released")], [])
    Release(_), _ -> Accept([], [])
  }
}

pub fn react(
  state: State,
  _at: Timestamp,
  signal: Signal,
) -> Reaction(Signal, Change) {
  let Delivered(text, came) = signal
  case came, state {
    _, Sending("hold") -> canton.SetAside("a result came for a notice held")
    // The result of a call made before the notice was sent again; a
    // notice released takes the result it held.
    _, Sending(current) if current != text && current != "released" ->
      Reaction([], [])
    Answered(receipt), Sending(..) -> Reaction([Receipted(receipt)], [])
    contract.PassedOver(by, because), Sending(..) ->
      Reaction([PassedOver(by, because)], [])
    // An uncertain result is the rules' to decide: these call again, under
    // a new call, when the notice asked for it.
    Refused(Uncertain(_)), Sending("again:" <> text) ->
      Reaction([Requested(text)], [canton.call(mailer(), text)])
    Refused(Uncertain(reason)), Sending(..) -> Reaction([NotKnown(reason)], [])
    Refused(Failed(reason)), Sending(..) -> Reaction([Failing(reason)], [])
    _, _ -> Reaction([], [])
  }
}

pub fn evolve(_state: State, change: Change) -> State {
  case change {
    Requested(text) -> Sending(text)
    Receipted(receipt) -> Sent(receipt)
    NotKnown(reason) -> Unsure(reason)
    Failing(reason) -> Bounced(reason)
    PassedOver(by, because) -> Dropped(by, because)
  }
}

pub fn initial() -> State {
  Draft
}

/// The notices, hearing the mailer's results.
pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Signal, Nil, Refusal) {
  hearing(storage, mailer())
}

/// The notices of a later release, which reads every input of the mailer.
pub fn later(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Signal, Nil, Refusal) {
  hearing(storage, later_mailer())
}

fn hearing(
  storage: Storage(State, Command, Change),
  mailer: Outside(String, String, String),
) -> canton.Definition(State, Command, Signal, Nil, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    signals: signals(),
    answer: canton.no_answer,
    hears: [
      canton.on_result(mailer, fn(_partition, text, came) {
        Delivered(text, came)
      }),
    ],
  )
}

/// The same rules, declaring no hearing for the mailer's results: calling
/// it is a defect.
pub fn deaf(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Signal, Nil, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    signals: signals(),
    answer: canton.no_answer,
    hears: [],
  )
}
