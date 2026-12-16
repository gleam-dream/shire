//// Test support: a clerk who files tickets at the desk. Filing asks the
//// desk for the ticket's verdict, and the clerk keeps every answer it
//// hears, in the order heard; forwarding tells the desk, and hears
//// nothing back.

import canton.{Accept, Decider, Reaction}
import canton/contract.{type Inbox, type Reply}
import canton/storage.{type Storage}
import conformance/support/codecs
import conformance/support/desk

pub type State {
  State(heard: List(#(String, Reply(desk.Verdict, Nil))))
}

pub type Command {
  File(clerk: String, desk: String, ticket: String)
  Forward(clerk: String, desk: String, ticket: String)
}

pub type Signal {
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
) -> canton.Defined(State, _, Command, Signal, Nil, Nil) {
  canton.from_decider(
    decider: Decider(
      decide: fn(_state, _at, command) {
        case command {
          File(desk:, ticket:, ..) ->
            Accept([], [canton.ask(desk.inbox(), desk.Request(desk, ticket))])
          Forward(desk:, ticket:, ..) ->
            Accept([], [canton.tell(desk.inbox(), desk.Request(desk, ticket))])
        }
      },
      react: fn(_state, _at, signal) {
        let Heard(ticket:, came:) = signal
        Reaction([Kept(ticket, came)], [])
      },
      evolve: fn(state: State, change) {
        let Kept(ticket:, came:) = change
        State([#(ticket, came), ..state.heard])
      },
    ),
    storage:,
    accepts: inbox(),
    signals: codecs.term(),
    answer: canton.no_answer,
    hears: [
      canton.on_answer(desk.inbox(), fn(asked, came) {
        case asked {
          desk.Request(ticket:, ..) -> Heard(ticket, came)
          _ -> Heard("", came)
        }
      }),
    ],
  )
}
