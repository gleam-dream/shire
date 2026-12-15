//// The reference flow's numbers: a series of numbers (one partition per
//// series) that orders take in order. A take holds the lowest free number
//// for an order; a use makes it the order's for good; a free gives it
//// back; a void keeps it used and never gives it to another order (it was
//// shown outside). Nothing expires: a number held by a live order stays
//// held, and the reconciliation finds one that leaked.

import canton.{type Decision, Accept, Decider, Refuse}
import canton/contract.{type Inbox, type Name}
import canton/storage.{type Storage}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option
import support/rig

pub type Status {
  Held
  Used
  Voided
}

pub type Entry {
  Entry(order: String, status: Status)
}

/// The numbers taken from a series, by number.
pub type State {
  State(taken: Dict(Int, Entry))
}

pub type Command {
  /// Hold the lowest free number for `order` (an ask: answers it).
  Take(series: String, order: String)
  /// The order's held number is its own for good (an ask).
  Use(series: String, order: String)
  /// Give the order's number back, held or used (never refused).
  Free(series: String, order: String)
  /// Keep the order's number used, never to be given again.
  Void(series: String, order: String)
}

pub type Change {
  Taken(number: Int, order: String)
  Marked(number: Int, status: Status)
  Freed(number: Int)
}

pub type Answer {
  Number(n: Int)
  Done
}

pub type Refusal {
  NoNumberHeld
}

pub fn name() -> Name {
  contract.name("numbers")
}

pub fn inbox() -> Inbox(Command, Answer, Refusal) {
  contract.inbox(
    of: name(),
    version: 1,
    commands: rig.term(),
    key: fn(command: Command) { contract.partition(command.series) },
  )
  |> contract.answering(with: rig.term())
  |> contract.refusing(with: rig.term())
}

pub fn initial() -> State {
  State(dict.new())
}

pub fn decider() -> canton.Decider(State, Command, Change, Refusal) {
  Decider(decide:, evolve:)
}

/// The number an order holds or used, if any.
pub fn of_order(state: State, order: String) -> Result(#(Int, Entry), Nil) {
  dict.to_list(state.taken)
  |> list.find(fn(one) { { one.1 }.order == order })
}

/// The number the next take would hold.
pub fn lowest_free(state: State) -> Int {
  lowest(state.taken, 1)
}

fn lowest(taken: Dict(Int, Entry), n: Int) -> Int {
  case dict.has_key(taken, n) {
    True -> lowest(taken, n + 1)
    False -> n
  }
}

pub fn decide(
  state: State,
  command: Command,
) -> Decision(Command, Change, Refusal) {
  case command {
    Take(_, order) ->
      case of_order(state, order) {
        // Asked again: answer the number it holds. The answer sees only
        // the command and its changes, never the state, so the number is
        // said again as a change that changes nothing (see the findings).
        Ok(#(n, _)) -> Accept([Taken(n, order)], [])
        Error(Nil) -> Accept([Taken(lowest_free(state), order)], [])
      }
    Use(_, order) ->
      case of_order(state, order) {
        Ok(#(n, Entry(status: Held, ..))) -> Accept([Marked(n, Used)], [])
        Ok(#(_, Entry(status: Used, ..))) -> Accept([], [])
        _ -> Refuse(NoNumberHeld)
      }
    Free(_, order) ->
      case of_order(state, order) {
        Ok(#(n, Entry(status: Held, ..))) | Ok(#(n, Entry(status: Used, ..))) ->
          Accept([Freed(n)], [])
        _ -> Accept([], [])
      }
    Void(_, order) ->
      case of_order(state, order) {
        Ok(#(n, Entry(status: Held, ..))) | Ok(#(n, Entry(status: Used, ..))) ->
          Accept([Marked(n, Voided)], [])
        _ -> Accept([], [])
      }
  }
}

pub fn evolve(state: State, change: Change) -> State {
  case change {
    Taken(n, order) ->
      case dict.get(state.taken, n) {
        Ok(Entry(order: was, ..)) if was == order -> state
        _ -> State(dict.insert(state.taken, n, Entry(order, Held)))
      }
    Marked(n, status) ->
      State(
        dict.upsert(state.taken, n, fn(entry) {
          case entry {
            option.Some(entry) -> Entry(..entry, status:)
            option.None -> Entry("", status)
          }
        }),
      )
    Freed(n) -> State(dict.delete(state.taken, n))
  }
}

/// What a take answers: the number the order holds.
pub fn answer(command: Command, changes: List(Change)) -> Answer {
  case command, changes {
    _, [Taken(n, _)] -> Number(n)
    _, _ -> Done
  }
}

pub fn definition(
  storage: Storage(State, Command, Change),
) -> canton.Definition(State, Command, Answer, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(),
    answer:,
    hears: [],
  )
}
