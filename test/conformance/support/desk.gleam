//// Test support: a desk that owes its answers. One partition per desk; a
//// ticket requested there is answered once it is decided: at once if it
//// was decided before, otherwise owed until a decision of the ticket, the
//// desk's closing or the ticket's lapse an hour later settles it. Its
//// answer is the ticket's verdict as the desk then holds it. Some commands
//// settle what they must not: another desk's ticket, or through another
//// context's inbox.

import canton.{type Decision, type Reaction, Accept, Decider, Owe, Reaction}
import canton/contract.{type Codec, type Inbox}
import canton/storage.{type Storage}
import conformance/support/codecs
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

pub type State {
  State(tickets: Dict(String, Ticket))
}

pub type Ticket {
  /// Undecided, requested `waiting` times: each request is an answer owed
  /// to an equal command, settled one at a time.
  Pending(waiting: Int)
  Granted
  Denied
}

pub type Command {
  /// Ask for a ticket's verdict.
  Request(desk: String, ticket: String)
  /// Decide a ticket, settling as `settles` says.
  Decide(desk: String, ticket: String, granted: Bool, settles: Settles)
  /// Grant a ticket, owing the answer and settling it in the same turn.
  Quick(desk: String, ticket: String)
  /// Deny every ticket still pending, and settle everything owed.
  Close(desk: String)
  /// Settle a request of another desk: a defect.
  Stray(desk: String)
  /// Settle through another context's inbox: a defect.
  Foreign(desk: String)
}

/// What a decision settles.
pub type Settles {
  /// The earliest request of its own ticket.
  Own
  /// Every request of its own ticket.
  Every
  /// Everything owed.
  All
  /// Nothing.
  Nothing
}

pub type Signal {
  /// A ticket's hour ran out.
  Lapse(desk: String, ticket: String)
}

pub type Change {
  Opened(ticket: String)
  Requested(ticket: String)
  Decided(ticket: String, granted: Bool)
  Closed
}

/// A ticket's verdict as the desk holds it when it answers.
pub type Verdict {
  Yes
  No
  Undecided
}

pub fn name() -> contract.Name {
  contract.name("desk")
}

pub fn inbox() -> Inbox(Command, Verdict, Nil) {
  inbox_named(name())
  |> contract.answering(with: codecs.term())
}

fn inbox_named(name: contract.Name) -> Inbox(Command, Nil, Nil) {
  contract.inbox(of: name, commands: codecs.term(), key: fn(command: Command) {
    contract.partition(command.desk)
  })
}

pub fn signals() -> Codec(Signal) {
  codecs.term()
}

pub fn initial() -> State {
  State(dict.new())
}

/// How long a ticket waits for its decision.
pub fn patience() -> duration.Duration {
  duration.hours(1)
}

pub fn decide(
  state: State,
  at: Timestamp,
  command: Command,
) -> Decision(Signal, Change, Nil) {
  case command {
    Request(desk:, ticket:) ->
      case dict.get(state.tickets, ticket) {
        Ok(Granted) | Ok(Denied) -> Accept([], [])
        Ok(Pending(_)) -> Owe([Requested(ticket)], [])
        Error(Nil) ->
          Owe([Opened(ticket)], [
            canton.arm(
              at: timestamp.add(at, patience()),
              signal: Lapse(desk, ticket),
            ),
          ])
      }
    Decide(desk:, ticket:, granted:, settles:) ->
      Accept([Decided(ticket, granted)], case settles {
        Own -> [canton.settle(inbox(), Request(desk, ticket))]
        Every -> every_request(state, desk, ticket)
        All -> [canton.settle_all()]
        Nothing -> []
      })
    Quick(..) ->
      Owe([Decided(command.ticket, True)], [
        canton.settle(inbox(), command),
      ])
    Close(_) -> Accept([Closed], [canton.settle_all()])
    Stray(_) -> Accept([], [canton.settle(inbox(), Request("elsewhere", "t"))])
    Foreign(desk) ->
      Accept([], [
        canton.settle(
          inbox_named(contract.name("other"))
            |> contract.answering(codecs.term()),
          Request(desk, "t"),
        ),
      ])
  }
}

pub fn react(
  state: State,
  _at: Timestamp,
  signal: Signal,
) -> Reaction(Signal, Change) {
  let Lapse(desk:, ticket:) = signal
  case dict.get(state.tickets, ticket) {
    Ok(Pending(_)) ->
      Reaction([Decided(ticket, False)], every_request(state, desk, ticket))
    _ -> Reaction([], [])
  }
}

/// A settle of each request of a ticket that waits.
fn every_request(
  state: State,
  desk: String,
  ticket: String,
) -> List(canton.Effect(Signal)) {
  case dict.get(state.tickets, ticket) {
    Ok(Pending(waiting)) ->
      list.repeat(canton.settle(inbox(), Request(desk, ticket)), waiting)
    _ -> []
  }
}

pub fn evolve(state: State, change: Change) -> State {
  case change {
    Opened(ticket) -> State(dict.insert(state.tickets, ticket, Pending(1)))
    Requested(ticket) ->
      State(
        dict.upsert(state.tickets, ticket, fn(found) {
          case found {
            Some(Pending(waiting)) -> Pending(waiting + 1)
            Some(other) -> other
            None -> Pending(1)
          }
        }),
      )
    Decided(ticket, granted) ->
      State(
        dict.insert(state.tickets, ticket, case granted {
          True -> Granted
          False -> Denied
        }),
      )
    Closed ->
      State(
        dict.map_values(state.tickets, fn(_, ticket) {
          case ticket {
            Pending(_) -> Denied
            other -> other
          }
        }),
      )
  }
}

/// A command's verdict: its ticket's, as the state holds it.
pub fn answer(
  command: Command,
  state: State,
  _changes: List(Change),
) -> Verdict {
  let ticket = case command {
    Request(ticket:, ..) | Decide(ticket:, ..) | Quick(ticket:, ..) -> ticket
    Close(_) | Stray(_) | Foreign(_) -> ""
  }
  case dict.get(state.tickets, ticket) {
    Ok(Granted) -> Yes
    Ok(Denied) -> No
    _ -> Undecided
  }
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Defined(State, _, Command, Signal, Verdict, Nil) {
  canton.from_decider(
    decider: Decider(decide:, react:, evolve:),
    storage:,
    accepts: inbox(),
    signals: signals(),
    answer:,
    hears: [],
  )
}

/// A storage that loads, for a command of one ticket, only that ticket:
/// as an author's storage that reads only the rows a command needs. It
/// saves the changes onto the whole state it keeps in `whole`.
pub fn partial(
  whole: Storage(State, Command, Change),
) -> Storage(State, Command, Change) {
  storage.Storage(
    runs_on: whole.runs_on,
    load: fn(turn, need) {
      case whole.load(turn, storage.Whole), need {
        Ok(state), storage.For(Request(ticket:, ..))
        | Ok(state), storage.For(Decide(ticket:, ..))
        | Ok(state), storage.For(Quick(ticket:, ..))
        -> Ok(State(dict.take(state.tickets, [ticket])))
        loaded, _ -> loaded
      }
    },
    save: fn(turn, changed: storage.Changed(State, Change)) {
      case whole.load(turn, storage.Whole) {
        Error(_) -> Error(storage.SaveFailed("the whole state did not load"))
        Ok(before) ->
          whole.save(
            turn,
            storage.Changed(
              before:,
              changes: changed.changes,
              after: list.fold(changed.changes, before, evolve),
            ),
          )
      }
    },
  )
}
