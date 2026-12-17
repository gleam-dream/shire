//// Test support: an approval as a workflow, one partition per approval.
//// Opening it calls an outside model on its subject and waits a minute
//// for it. The model approves it, which settles it, or is unsure, which
//// hands it to a person; so does the model's deadline. A person has two
//// days, and each time they pass the approval is announced overdue and the
//// person has two days more, up to three reminders: after that the
//// approval rests with the person, reminded no more. A person's verdict
//// settles it, whether or not it still waits. A model's result while a
//// person has it, or after it is settled, changes nothing.

import canton
import canton/contract.{
  type Codec, type Inbox, type NotDone, type Outside, type Topic, Codec,
  DecodeError, Uncertain,
}
import canton/storage.{type Storage}
import canton/system
import canton/workflow.{
  type Answering, type Next, type Run, AnswerAtRest, Keep, Rest, Wait,
}
import canton_conformance/support/codecs
import gleam/int
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}

pub type State {
  New
  /// The model has it.
  Modelling(approval: String, subject: String)
  /// A person has it until `due`, and was reminded `reminders` times.
  WithPerson(approval: String, subject: String, reminders: Int, due: Timestamp)
  /// Approved by `by`: "model", or a person.
  Approved(by: String)
  Rejected(by: String)
}

pub type Command {
  Open(approval: String, subject: String)
  /// A person's verdict.
  Verdict(approval: String, by: String, approve: Bool)
}

/// What an approval hears: what the model said, "approve" or anything
/// else.
pub type Heard {
  Modelled(came: Result(String, NotDone(Nil)))
}

/// What an approval arms: its deadlines.
pub type Timer {
  /// The model's deadline.
  ModelLate
  /// The person's deadline.
  Overdue
}

pub type Refusal {
  AlreadyOpen
  Unexpected
}

/// How long the model has.
pub fn model_time() -> Duration {
  duration.minutes(1)
}

/// How long a person has, each time.
pub fn person_time() -> Duration {
  duration.hours(48)
}

// The contract.

pub fn model() -> Outside(String, String, Nil) {
  contract.outside(
    called: "model",
    input: codecs.text(),
    output: codecs.text(),
    patience: model_time(),
  )
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name("approval"),
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.approval) },
  )
  |> contract.refusing(with: refusals())
}

/// An approval a person let pass a deadline.
pub fn overdue() -> Topic(String) {
  contract.topic(
    of: contract.name("approval"),
    kind: "overdue",
    codec: codecs.text(),
  )
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command) {
      case command {
        Open(approval, subject) -> join(["open", approval, subject])
        Verdict(approval, by, approve) ->
          join(["verdict", approval, by, bool(approve)])
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["open", approval, subject] -> Ok(Open(approval, subject))
        ["verdict", approval, by, "yes"] -> Ok(Verdict(approval, by, True))
        ["verdict", approval, by, "no"] -> Ok(Verdict(approval, by, False))
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

pub fn timers() -> Codec(Timer) {
  Codec(
    encode: fn(timer) {
      case timer {
        ModelLate -> "model-late"
        Overdue -> "overdue"
      }
    },
    decode: fn(text) {
      case text {
        "model-late" -> Ok(ModelLate)
        "overdue" -> Ok(Overdue)
        _ -> Error(DecodeError("not a timer: " <> text))
      }
    },
  )
}

fn refusals() -> Codec(Refusal) {
  Codec(
    encode: fn(refusal) {
      case refusal {
        AlreadyOpen -> "already-open"
        Unexpected -> "unexpected"
      }
    },
    decode: fn(text) {
      case text {
        "already-open" -> Ok(AlreadyOpen)
        "unexpected" -> Ok(Unexpected)
        _ -> Error(DecodeError("not a refusal: " <> text))
      }
    },
  )
}

fn join(parts: List(String)) -> String {
  string.join(parts, "|")
}

fn bool(yes: Bool) -> String {
  case yes {
    True -> "yes"
    False -> "no"
  }
}

// The rules.

/// A person has it, reminded `reminders` times, for two days from `at`.
fn with_person(
  approval: String,
  subject: String,
  reminders: Int,
  at: Timestamp,
  effects: List(canton.Effect(Timer)),
) -> Next(State, Timer) {
  let due = timestamp.add(at, person_time())
  Wait(
    WithPerson(approval, subject, reminders, due),
    until: workflow.deadline(at: due, fires: Overdue),
    effects:,
  )
}

pub fn decide(
  state: State,
  at: Timestamp,
  command: Command,
) -> Result(Answering(State, Timer), Refusal) {
  case state, command {
    New, Open(approval, subject) ->
      Ok(
        AnswerAtRest(
          Wait(
            Modelling(approval, subject),
            until: workflow.deadline(
              at: timestamp.add(at, model_time()),
              fires: ModelLate,
            ),
            effects: [canton.call(model(), subject)],
          ),
        ),
      )
    _, Open(..) -> Error(AlreadyOpen)
    WithPerson(..), Verdict(_, by, True) ->
      Ok(AnswerAtRest(Rest(Approved(by), [])))
    WithPerson(..), Verdict(_, by, False) ->
      Ok(AnswerAtRest(Rest(Rejected(by), [])))
    _, Verdict(..) -> Error(Unexpected)
  }
}

pub fn react(
  state: State,
  at: Timestamp,
  heard: Heard,
) -> Result(Next(State, Timer), String) {
  Ok(case state, heard {
    Modelling(..), Modelled(Ok("approve")) -> Rest(Approved("model"), [])
    Modelling(approval, subject), Modelled(_) ->
      with_person(approval, subject, 0, at, [])
    // Too late, or nothing to do: nothing moves.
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
    Modelling(approval, subject), ModelLate ->
      with_person(approval, subject, 0, at, [])
    // Three reminders: it rests with the person, reminded no more.
    WithPerson(approval:, subject:, reminders:, ..), Overdue if reminders >= 3 ->
      Rest(WithPerson(approval, subject, reminders, at), [])
    WithPerson(approval:, subject:, reminders:, ..), Overdue ->
      with_person(approval, subject, reminders + 1, at, [
        canton.announce(overdue(), approval),
      ])
    // Too late, or nothing to do: nothing moves.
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
    named: contract.name("approval"),
    storage:,
    evolve: workflow.evolve,
  )
  |> canton.accepts(inbox(), decide: workflow.deciding(decide))
  |> canton.hears(
    [
      canton.on_result(model(), fn(_subject, came) { Modelled(result_of(came)) }),
    ],
    react: workflow.reacting(react),
  )
  |> canton.timers(codec: timers(), fire: workflow.reacting(fire))
}

/// What the model says of a subject: "approve" approves it, "unsure" is an
/// uncertain result, anything else is said back.
pub fn model_says(
  _id: contract.Id,
  subject: String,
) -> system.Performed(String, Nil) {
  case subject {
    "unsure" -> system.Finished(Error(Uncertain("no reply")))
    "fine" -> system.Finished(Ok("approve"))
    other ->
      system.Finished(Ok("doubt:" <> int.to_string(string.length(other))))
  }
}

/// A call's result as these rules read it: a person's skip of the call
/// leaves its outcome unknown.
fn result_of(
  came: contract.Reply(output, NotDone(Nil)),
) -> Result(output, NotDone(Nil)) {
  case came {
    contract.Answered(output) -> Ok(output)
    contract.Refused(uncertain) -> Error(uncertain)
    contract.PassedOver(by:, because:) ->
      Error(contract.Uncertain("passed over by " <> by <> ": " <> because))
  }
}
