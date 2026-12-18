//// Test support: a clerk who files tickets at the desk. Filing asks the
//// desk for the ticket's verdict, and the clerk keeps every answer it
//// hears, in the order heard; forwarding tells the desk, and hears
//// nothing back.

import shire.{Accept, Reaction}
import shire/contract.{type Inbox, type Reply}
import shire/storage.{type Storage}
import shire_conformance/support/codecs
import shire_conformance/support/desk

pub type State {
  State(heard: List(#(String, Reply(desk.Verdict, Nil))))
}

pub type Command {
  File(clerk: String, desk: String, ticket: String)
  Forward(clerk: String, desk: String, ticket: String)
}

/// What the clerk hears: the desk's answer to a ticket.
pub type Heard {
  Heard(ticket: String, came: Reply(desk.Verdict, Nil))
}

pub type Change {
  Kept(ticket: String, came: Reply(desk.Verdict, Nil))
}

pub fn name() -> contract.Name {
  contract.name("clerk")
}

pub fn inbox() -> Inbox(Command, Nil, Nil) {
  contract.inbox(of: name(), commands: codecs.term(), key: fn(command: Command) {
    contract.partition(command.clerk)
  })
}

pub fn initial() -> State {
  State([])
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> shire.Defined(State, Change, Command, shire.NoTimer, Nil, Nil) {
  shire.state_machine(named: name(), storage:, evolve: fn(state: State, change) {
    let Kept(ticket:, came:) = change
    State([#(ticket, came), ..state.heard])
  })
  |> shire.accepts(inbox(), decide: fn(_state, _at, command) {
    case command {
      File(desk:, ticket:, ..) ->
        Accept([], [shire.ask(desk.inbox(), desk.Request(desk, ticket))])
      Forward(desk:, ticket:, ..) ->
        Accept([], [shire.tell(desk.inbox(), desk.Request(desk, ticket))])
    }
  })
  |> shire.hears(
    [
      shire.on_answer(desk.inbox(), fn(asked, came) {
        case asked {
          desk.Request(ticket:, ..) -> Heard(ticket, came)
          _ -> Heard("", came)
        }
      }),
    ],
    react: fn(_state, _at, heard) {
      let Heard(ticket:, came:) = heard
      Reaction([Kept(ticket, came)], [])
    },
  )
}
