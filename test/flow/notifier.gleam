//// The reference flow's notifier, a workflow (one partition per order):
//// once an order is issued it tells the customer through the provider,
//// tries three times with a pause between, then waits on a person, whose
//// word tries again. It never undoes the order. Once the customer is
//// told, the order heard again or the provider's late answer is taken
//// with nothing to do, and a person's word is refused.

import canton
import canton/contract.{type Inbox, type Name, type Uncertain}
import canton/storage.{type Storage}
import canton/workflow.{type Next, type Run, End, Stay, Wait, Workflow}
import flow/order
import flow/outside.{type Delivered, Notice}
import gleam/int
import gleam/option
import gleam/time/duration
import support/rig

pub type State {
  New
  /// Asked the provider, try `try`.
  Telling(order: String, customer: String, try: Int)
  Pausing(order: String, customer: String, try: Int)
  /// A person's word at wait `wait`.
  WithPerson(order: String, customer: String, try: Int, wait: Int, why: String)
  Told(tries: Int)
}

pub type Command {
  /// The order was issued.
  Tell(order: String, customer: String)
  Came(
    order: String,
    notice: outside.Notice,
    came: Result(Delivered, Uncertain),
  )
  Late(order: String)
  Again(order: String)
  /// A person says to tell the customer again, at the wait they saw.
  Resend(order: String, wait: Int, by: String)
}

pub type Refusal {
  NotNow
  StaleWait(now: Int)
}

pub const tries = 3

pub fn name() -> Name {
  contract.name("notifier")
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: name(),
    version: 1,
    commands: rig.term(),
    key: fn(command: Command) { contract.partition(command.order) },
  )
  |> contract.refusing(with: rig.term())
}

pub fn flow() -> workflow.Workflow(State, Command, Refusal) {
  Workflow(initial: New, step:, after:)
}

fn telling(order, customer, try) -> Next(State, Command) {
  Wait(Telling(order, customer, try), duration.minutes(1), Late(order), [
    canton.call(outside.provider(), Notice(order, customer, try)),
  ])
}

/// Changes nothing: the run waits on as it stands; before it began,
/// nothing is expected.
fn stay(state: State) -> Result(Next(State, Command), Refusal) {
  case state {
    Telling(..) | Pausing(..) | WithPerson(..) -> Ok(Stay([]))
    New | Told(_) -> Error(NotNow)
  }
}

/// Once told: what comes late is taken with nothing to do, and a person's
/// word is refused.
pub fn after(
  _state: State,
  command: Command,
) -> Result(List(canton.Effect(Command)), Refusal) {
  case command {
    Tell(..) | Came(..) | Late(_) | Again(_) -> Ok([])
    Resend(..) -> Error(NotNow)
  }
}

fn failed(order, customer, try) -> Result(Next(State, Command), Refusal) {
  case try < tries {
    True ->
      Ok(
        Wait(
          Pausing(order, customer, try),
          duration.seconds(try),
          Again(order),
          [],
        ),
      )
    False ->
      Ok(
        Wait(
          WithPerson(
            order,
            customer,
            try,
            1,
            "the customer not told after "
              <> int.to_string(try)
              <> " tries: the provider does not answer",
          ),
          duration.hours(1),
          Late(order),
          [],
        ),
      )
  }
}

pub fn step(
  state: State,
  command: Command,
) -> Result(Next(State, Command), Refusal) {
  case state, command {
    New, Tell(order, customer) -> Ok(telling(order, customer, 1))
    // The same order heard again: it is being told already.
    _, Tell(..) -> stay(state)
    Telling(order, customer, try), Came(notice:, came:, ..)
      if notice.try == try
    ->
      case came {
        Ok(_) -> Ok(End(Told(try), []))
        Error(_) -> failed(order, customer, try)
      }
    Telling(order, customer, try), Late(..) -> failed(order, customer, try)
    Pausing(order, customer, try), Again(..) ->
      Ok(telling(order, customer, try + 1))
    WithPerson(order, customer, try, wait, _), Resend(wait: at, ..) ->
      case at == wait {
        True -> Ok(telling(order, customer, try + 1))
        False -> Error(StaleWait(wait))
      }
    _, Resend(..) -> Error(NotNow)
    _, _ -> stay(state)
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
      canton.on_fact(order.issued(), fn(fact: order.IssuedFact) {
        option.Some(Tell(fact.order, fact.customer))
      }),
      canton.on_result(outside.provider(), fn(partition, notice, came) {
        Came(contract.partition_text(partition), notice, result_of(came))
      }),
    ],
  )
}

/// A call's result as these rules read it: a person's skip of the call
/// leaves its outcome unknown.
fn result_of(
  came: contract.Reply(output, contract.Uncertain),
) -> Result(output, contract.Uncertain) {
  case came {
    contract.Answered(output) -> Ok(output)
    contract.Refused(uncertain) -> Error(uncertain)
    contract.PassedOver(by:, because:) ->
      Error(contract.Uncertain("passed over by " <> by <> ": " <> because))
  }
}
