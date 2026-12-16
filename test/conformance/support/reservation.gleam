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
import canton/workflow.{type Next, type Run, Rest, Stay, Wait, Workflow}
import conformance/support/codecs
import conformance/support/holds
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

pub type Signal {
  /// What the holds answered.
  Answered(came: Reply(holds.Answer, holds.Refusal))
  /// The deadline.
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

pub fn flow() -> workflow.Workflow(State, Command, Signal, Refusal) {
  Workflow(initial: New, decide:, react:)
}

pub fn decide(
  state: State,
  at: Timestamp,
  command: Command,
) -> Result(Next(State, Signal), Refusal) {
  let Reserve(reservation, account, amount) = command
  case state {
    Asking(..) | Kept(..) -> Error(AlreadyReserved(state))
    New | Refused(..) | GaveUp(..) | LetGo(..) ->
      Ok(
        Wait(
          Asking(account),
          until: workflow.deadline(
            at: timestamp.add(at, duration.minutes(5)),
            fires: TooLate,
          ),
          effects: [
            canton.ask(holds.inbox(), holds.Place(account, reservation, amount)),
          ],
        ),
      )
  }
}

pub fn react(
  state: State,
  _at: Timestamp,
  signal: Signal,
) -> Result(Next(State, Signal), String) {
  Ok(case state, signal {
    Asking(account), Answered(contract.Answered(_)) -> Rest(Kept(account), [])
    Asking(account), Answered(_) -> Rest(Refused(account), [])
    Asking(account), TooLate -> Rest(GaveUp(account), [])
    // A late hold corrects a reservation that gave up.
    GaveUp(account), Answered(contract.Answered(holds.HoldPlaced(hold, _))) ->
      Rest(LetGo(account), [
        canton.tell(holds.inbox(), holds.Expire(account, hold)),
      ])
    _, _ -> Stay([])
  })
}

pub fn initial() -> Run(State, Signal) {
  workflow.initial_run(flow())
}

pub fn definition(
  storage: Storage(Run(State, Signal), Command, workflow.Moved(State, Signal)),
) -> canton.Defined(Run(State, Signal), _, Command, Signal, Nil, Refusal) {
  canton.from_decider(
    decider: workflow.decider(flow()),
    storage:,
    accepts: inbox(),
    signals: codecs.term(),
    answer: canton.no_answer,
    hears: [
      canton.on_answer(holds.inbox(), fn(_asked, came) { Answered(came) }),
    ],
  )
}
