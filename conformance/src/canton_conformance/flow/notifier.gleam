//// The reference flow's notifier, a workflow (one partition per order):
//// once an order is issued it tells the customer through the provider,
//// tries three times with a pause between, then waits on a person, whose
//// word tries again; a person who does not answer within the hour is
//// waited for anew. It never undoes the order. Once the customer is told,
//// the order heard again or the provider's late answer changes nothing,
//// and a person's word is refused.

import canton
import canton/contract.{type Inbox, type Name}
import canton/storage.{type Storage}
import canton/workflow.{
  type Answering, type Next, type Run, AnswerAtRest, Keep, Rest, Wait,
}
import canton_conformance/flow/order
import canton_conformance/flow/outside.{type Delivered, Notice}
import canton_conformance/support/codecs
import gleam/int
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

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
  /// A person says to tell the customer again, at the wait they saw.
  Resend(order: String, wait: Int, by: String)
}

/// What a notifier hears.
pub type Heard {
  /// The order was issued.
  Tell(order: String, customer: String)
  Came(notice: outside.Notice, came: Result(Delivered, String))
}

/// What a notifier arms: its deadlines.
pub type Timer {
  Late
  Again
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
  contract.inbox(of: name(), commands: codecs.term(), key: fn(command: Command) {
    contract.partition(command.order)
  })
  |> contract.refusing(with: codecs.term())
}

fn telling(order, customer, try, at) -> Next(State, Timer) {
  Wait(
    Telling(order, customer, try),
    until: after(at, duration.minutes(1), Late),
    effects: [canton.call(outside.provider(), Notice(order, customer, try))],
  )
}

fn after(
  at: Timestamp,
  wait: duration.Duration,
  fires: Timer,
) -> workflow.Deadlines(Timer) {
  workflow.deadline(at: timestamp.add(at, wait), fires:)
}

fn failed(order, customer, try, at) -> Next(State, Timer) {
  case try < tries {
    True ->
      Wait(
        Pausing(order, customer, try),
        until: after(at, duration.seconds(try), Again),
        effects: [],
      )
    False -> with_person(order, customer, try, 1, at)
  }
}

fn with_person(order, customer, try, wait, at) -> Next(State, Timer) {
  Wait(
    WithPerson(
      order,
      customer,
      try,
      wait,
      "the customer not told after "
        <> int.to_string(try)
        <> " tries: the provider does not answer",
    ),
    until: after(at, duration.hours(1), Late),
    effects: [],
  )
}

pub fn decide(
  state: State,
  at: Timestamp,
  command: Command,
) -> Result(Answering(State, Timer), Refusal) {
  let Resend(wait: seen, ..) = command
  case state {
    WithPerson(order, customer, try, wait, _) if seen == wait ->
      Ok(AnswerAtRest(telling(order, customer, try + 1, at)))
    WithPerson(wait:, ..) -> Error(StaleWait(wait))
    _ -> Error(NotNow)
  }
}

pub fn react(
  state: State,
  at: Timestamp,
  heard: Heard,
) -> Result(Next(State, Timer), String) {
  Ok(case state, heard {
    New, Tell(order, customer) -> telling(order, customer, 1, at)
    Telling(order, customer, try), Came(notice:, came:) if notice.try == try ->
      case came {
        Ok(_) -> Rest(Told(try), [])
        Error(_) -> failed(order, customer, try, at)
      }
    // The same order heard again, a late answer, or anything once told:
    // nothing to do.
    _, _ -> Keep(state, [])
  })
}

/// A deadline come due.
pub fn fire(
  state: State,
  at: Timestamp,
  timer: Timer,
) -> Result(Next(State, Timer), String) {
  Ok(case state, timer {
    Telling(order, customer, try), Late -> failed(order, customer, try, at)
    Pausing(order, customer, try), Again ->
      telling(order, customer, try + 1, at)
    // A person who did not answer in time: they are waited for anew.
    WithPerson(order, customer, try, wait, _), Late ->
      with_person(order, customer, try, wait, at)
    // A deadline of a move since dropped: nothing to do.
    _, _ -> Keep(state, [])
  })
}

pub fn initial() -> fn(contract.Partition) -> Run(State, Timer) {
  workflow.resting(fn(_) { New })
}

pub fn definition(
  storage: Storage(Run(State, Timer), Command, workflow.Moved(State, Timer)),
) -> workflow.Defined(State, Command, Timer, Nil, Refusal) {
  canton.context(named: name(), storage:, evolve: workflow.evolve)
  |> canton.accepts(inbox(), decide: workflow.deciding(decide))
  |> canton.hears(
    [
      canton.on_fact(
        order.issued(),
        from: canton.FromBeginning,
        as_heard: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.order), Tell(fact.order, fact.customer))]
        },
      ),
      canton.on_result(outside.provider(), fn(notice, came) {
        Came(notice, result_of(came))
      }),
    ],
    react: workflow.reacting(react),
  )
  |> canton.timers(codec: codecs.term(), fire: workflow.reacting(fire))
}

/// A call's result as these rules read it: a person's skip of the call
/// leaves its outcome unknown.
fn result_of(
  came: contract.Reply(output, contract.NotDone(Nil)),
) -> Result(output, String) {
  case came {
    contract.Answered(output) -> Ok(output)
    contract.Refused(contract.Uncertain(reason)) -> Error(reason)
    contract.Refused(contract.Failed(Nil)) -> Error("failed")
    contract.PassedOver(by:, because:) ->
      Error("passed over by " <> by <> ": " <> because)
  }
}
