//// Test support: a reservation as a workflow, one partition per
//// reservation. It asks the holds (`support/holds`) for a hold on an
//// account, named after the reservation, and waits five minutes for the
//// answer: held, it ends kept; refused, it ends refused; past its deadline
//// it gives up. After the end, a hold that comes late to a reservation
//// that gave up is let go, by telling the holds to expire it; anything
//// else that comes after the end is refused.

import canton
import canton/contract.{type Inbox, type Reply}
import canton/storage.{type Storage}
import canton/workflow.{type Next, type Run, End, Wait, Workflow}
import gleam/time/duration
import support/holds
import support/rig

pub type State {
  New
  Asking(account: String)
  Kept(account: String)
  Refused(account: String)
  GaveUp(account: String)
}

pub type Command {
  Reserve(reservation: String, account: String, amount: Int)
  /// What the holds answered.
  Answered(reservation: String, came: Reply(holds.Answer, holds.Refusal))
  /// The deadline.
  TooLate(reservation: String)
}

pub type Refusal {
  AlreadyReserved
  /// The reservation ended, as it stands.
  Over(state: State)
  Unexpected
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name("reservation"),
    version: 1,
    commands: rig.term(),
    key: fn(command: Command) { contract.partition(command.reservation) },
  )
  |> contract.refusing(with: rig.term())
}

// The rules.

pub fn flow() -> workflow.Workflow(State, Command, Refusal) {
  Workflow(initial: New, step:, after:)
}

pub fn step(
  state: State,
  command: Command,
) -> Result(Next(State, Command), Refusal) {
  case state, command {
    New, Reserve(reservation, account, amount) ->
      Ok(
        Wait(Asking(account), duration.minutes(5), TooLate(reservation), [
          canton.ask(holds.inbox(), holds.Place(account, reservation, amount)),
        ]),
      )
    _, Reserve(..) -> Error(AlreadyReserved)
    Asking(account), Answered(_, contract.Answered(_)) ->
      Ok(End(Kept(account), []))
    Asking(account), Answered(_, _) -> Ok(End(Refused(account), []))
    Asking(account), TooLate(_) -> Ok(End(GaveUp(account), []))
    _, _ -> Error(Unexpected)
  }
}

pub fn after(
  state: State,
  command: Command,
) -> Result(List(canton.Effect(Command)), Refusal) {
  case state, command {
    GaveUp(account), Answered(_, contract.Answered(holds.HoldPlaced(hold, _)))
    -> Ok([canton.tell(holds.inbox(), holds.Expire(account, hold))])
    _, _ -> Error(Over(state))
  }
}

pub fn initial() -> Run(State, Command) {
  workflow.not_started(flow())
}

pub fn definition(
  storage: Storage(Run(State, Command), Command, workflow.Moved(State, Command)),
) -> canton.Definition(Run(State, Command), Command, Nil, Refusal) {
  canton.context(
    decider: workflow.decider(flow()),
    storage:,
    accepts: inbox(),
    answer: canton.no_answer,
    hears: [
      canton.on_answer(holds.inbox(), fn(partition, _asked, came) {
        Answered(contract.partition_text(partition), came)
      }),
    ],
  )
}
