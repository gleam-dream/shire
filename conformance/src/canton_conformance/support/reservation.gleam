//// Test support: a reservation as a workflow, one partition per
//// reservation. It asks the holds (`support/holds`) for a hold on an
//// account, named after the reservation, and waits five minutes for the
//// answer: held, it rests kept; refused, it rests refused; past its
//// deadline it rests given up. A hold that comes late to a reservation
//// that gave up corrects it: the reservation rests let go, and tells the
//// holds to expire the hold. A reservation that rests refused, given up or
//// let go may be reserved again, and waits again.

import canton
import canton/contract.{type Inbox, type Reply}
import canton/storage.{type Storage}
import canton/workflow.{
  type Answering, type Next, type Run, AnswerAtRest, Keep, Rest, Wait,
}
import canton_conformance/support/codecs
import canton_conformance/support/holds
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

pub type State {
  New
  Asking(account: String)
  Kept(account: String)
  Refused(account: String)
  GaveUp(account: String)
  /// Gave up, then let go the hold that came late.
  LetGo(account: String)
}

pub type Command {
  Reserve(reservation: String, account: String, amount: Int)
}

/// What a reservation hears: what the holds answered.
pub type Heard {
  Answered(came: Reply(holds.Answer, holds.Refusal))
}

/// What a reservation arms: its deadline.
pub type Timer {
  TooLate
}

pub type Refusal {
  /// Asking, or kept: the reservation as it stands.
  AlreadyReserved(state: State)
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name("reservation"),
    commands: codecs.term(),
    key: fn(command: Command) { contract.partition(command.reservation) },
  )
  |> contract.refusing(with: codecs.term())
}

// The rules.

pub fn decide(
  state: State,
  at: Timestamp,
  command: Command,
) -> Result(Answering(State, Timer), Refusal) {
  let Reserve(reservation, account, amount) = command
  case state {
    Asking(..) | Kept(..) -> Error(AlreadyReserved(state))
    New | Refused(..) | GaveUp(..) | LetGo(..) ->
      Ok(
        AnswerAtRest(
          Wait(
            Asking(account),
            until: workflow.deadline(
              at: timestamp.add(at, duration.minutes(5)),
              fires: TooLate,
            ),
            effects: [
              canton.ask(
                holds.inbox(),
                holds.Place(account, reservation, amount),
              ),
            ],
          ),
        ),
      )
  }
}

pub fn react(
  state: State,
  _at: Timestamp,
  heard: Heard,
) -> Result(Next(State, Timer), String) {
  Ok(case state, heard {
    Asking(account), Answered(contract.Answered(_)) -> Rest(Kept(account), [])
    Asking(account), Answered(_) -> Rest(Refused(account), [])
    // A late hold corrects a reservation that gave up.
    GaveUp(account), Answered(contract.Answered(holds.HoldPlaced(hold, _))) ->
      Rest(LetGo(account), [
        canton.tell(holds.inbox(), holds.Expire(account, hold)),
      ])
    _, _ -> Keep(state, [])
  })
}

/// The deadline come due.
pub fn fire(
  state: State,
  _at: Timestamp,
  timer: Timer,
) -> Result(Next(State, Timer), String) {
  Ok(case state, timer {
    Asking(account), TooLate -> Rest(GaveUp(account), [])
    _, _ -> Keep(state, [])
  })
}

pub fn initial() -> fn(contract.Partition) -> Run(State, Timer) {
  workflow.resting(fn(_) { New })
}

pub fn definition(
  storage: Storage(Run(State, Timer), Command, workflow.Moved(State, Timer)),
) -> workflow.Defined(State, Command, Timer, Nil, Refusal) {
  canton.context(
    named: contract.name("reservation"),
    storage:,
    evolve: workflow.evolve,
  )
  |> canton.accepts(inbox(), decide: workflow.deciding(decide))
  |> canton.hears(
    [canton.on_answer(holds.inbox(), fn(_asked, came) { Answered(came) })],
    react: workflow.reacting(react),
  )
  |> canton.timers(codec: codecs.term(), fire: workflow.reacting(fire))
}
