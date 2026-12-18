//// Test support: approvals that a person gives on an existing screen, one
//// partition per run, and the listing of them that existing code reads.
//// Each approval is a command sent under the id of its origin, the
//// screen's own approval id: the state machine keeps who approved the
//// run, in order, and announces each approval. An approval by nobody is
//// refused. The rules do not tell one approval from another by its
//// content, so only the command id keeps an approval from applying twice.
//// The listing hears each approval announced and keeps, per run, who
//// approved it, in the order heard: the table existing code reads.

import gleam/list
import gleam/string
import shire.{Accept, Reaction, Refuse}
import shire/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import shire/storage.{type Storage}

pub type Command {
  Approve(run: String, by: String)
}

/// Who approved the run, the first first.
pub type State =
  List(String)

pub type Change {
  Approved(by: String)
}

pub type Refusal {
  Nobody
}

pub fn initial() -> State {
  []
}

pub fn evolve(state: State, change: Change) -> State {
  list.append(state, [change.by])
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command: Command) { command.run <> "|" <> command.by },
    decode: fn(text) {
      case string.split_once(text, "|") {
        Ok(#(run, by)) -> Ok(Approve(run:, by:))
        Error(Nil) -> Error(DecodeError("not an approval: " <> text))
      }
    },
  )
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name("approvals"),
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.run) },
  )
  |> contract.refusing(
    with: Codec(encode: fn(_) { "nobody" }, decode: fn(_) { Ok(Nobody) }),
  )
}

/// Each approval, as the run and who gave it.
pub fn approved() -> Topic(#(String, String)) {
  contract.topic(
    of: contract.name("approvals"),
    kind: "approved",
    codec: Codec(
      encode: fn(approved: #(String, String)) {
        approved.0 <> "|" <> approved.1
      },
      decode: fn(text) {
        case string.split_once(text, "|") {
          Ok(approved) -> Ok(approved)
          Error(Nil) -> Error(DecodeError("not an approval: " <> text))
        }
      },
    ),
  )
}

pub fn decide(_state: State, _at, command: Command) {
  case command.by {
    "" -> Refuse(Nobody)
    by ->
      Accept([Approved(by)], [shire.announce(approved(), #(command.run, by))])
  }
}

/// The approvals, their states kept by `storage`.
pub fn definition(
  storage: Storage(State, Command, Change),
) -> shire.Defined(State, Change, Command, shire.NoTimer, Nil, Refusal) {
  shire.state_machine(named: contract.name("approvals"), storage:, evolve:)
  |> shire.accepts(inbox(), decide:)
}

/// What the listing hears: who approved a run.
pub type Heard {
  Heard(by: String)
}

/// The listing: per run, who approved it, as heard, kept by `storage`.
pub fn listing(
  storage: Storage(State, shire.NoCommand, Change),
) -> shire.Defined(State, Change, shire.NoCommand, shire.NoTimer, Nil, Nil) {
  shire.state_machine(named: contract.name("listing"), storage:, evolve:)
  |> shire.hears(
    [
      shire.on_fact(approved(), from: shire.FromBeginning, as_heard: fn(heard) {
        let #(run, by) = heard.fact
        [#(contract.partition(run), Heard(by))]
      }),
    ],
    react: fn(_state, _at, heard: Heard) { Reaction([Approved(heard.by)], []) },
  )
}
