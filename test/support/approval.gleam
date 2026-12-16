//// Test support: an approval as a workflow, one partition per approval.
//// Opening it calls an outside model on its subject and waits a minute
//// for it. The model approves it, which ends it, or is unsure, which
//// hands it to a person; so does the model's deadline. A person has two
//// days, and each time they pass the approval is announced overdue and the
//// person has two days more, up to three reminders: after that the rules
//// refuse the deadline, and the library keeps it armed anyway. A person's
//// verdict ends it. A model's result while a person has it changes
//// nothing, and so does one after the end; anything else after the end is
//// refused.

import canton
import canton/contract.{
  type Codec, type Inbox, type Outside, type Topic, type Uncertain, Codec,
  DecodeError, Uncertain,
}
import canton/storage.{type Storage}
import canton/workflow.{type Next, type Run, End, Wait, Workflow}
import gleam/int
import gleam/string
import gleam/time/duration.{type Duration}
import support/codecs

pub type State {
  New
  /// The model has it.
  Modelling(subject: String)
  /// A person has it, and was reminded `reminders` times.
  WithPerson(subject: String, reminders: Int)
  /// Approved by `by`: "model", or a person.
  Approved(by: String)
  Rejected(by: String)
}

pub type Command {
  Open(approval: String, subject: String)
  /// What the model said: "approve", or anything else.
  Modelled(approval: String, came: Result(String, Uncertain))
  /// The model's deadline.
  ModelLate(approval: String)
  /// A person's verdict.
  Verdict(approval: String, by: String, approve: Bool)
  /// The person's deadline.
  Overdue(approval: String)
}

pub type Refusal {
  AlreadyOpen
  NoMoreReminders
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

pub fn model() -> Outside(String, String) {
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
        Modelled(approval, Ok(said)) -> join(["modelled", approval, "ok", said])
        Modelled(approval, Error(Uncertain(reason))) ->
          join(["modelled", approval, "unsure", reason])
        ModelLate(approval) -> join(["model-late", approval])
        Verdict(approval, by, approve) ->
          join(["verdict", approval, by, bool(approve)])
        Overdue(approval) -> join(["overdue", approval])
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["open", approval, subject] -> Ok(Open(approval, subject))
        ["modelled", approval, "ok", said] -> Ok(Modelled(approval, Ok(said)))
        ["modelled", approval, "unsure", reason] ->
          Ok(Modelled(approval, Error(Uncertain(reason))))
        ["model-late", approval] -> Ok(ModelLate(approval))
        ["verdict", approval, by, "yes"] -> Ok(Verdict(approval, by, True))
        ["verdict", approval, by, "no"] -> Ok(Verdict(approval, by, False))
        ["overdue", approval] -> Ok(Overdue(approval))
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

fn refusals() -> Codec(Refusal) {
  Codec(
    encode: fn(refusal) {
      case refusal {
        AlreadyOpen -> "already-open"
        NoMoreReminders -> "no-more-reminders"
        Unexpected -> "unexpected"
      }
    },
    decode: fn(text) {
      case text {
        "already-open" -> Ok(AlreadyOpen)
        "no-more-reminders" -> Ok(NoMoreReminders)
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

pub fn flow() -> workflow.Workflow(State, Command, Refusal) {
  Workflow(initial: New, step:, after:)
}

fn to_person(approval: String, subject: String) -> Next(State, Command) {
  Wait(WithPerson(subject, 0), person_time(), Overdue(approval), [])
}

pub fn step(
  state: State,
  command: Command,
) -> Result(Next(State, Command), Refusal) {
  case state, command {
    New, Open(approval, subject) ->
      Ok(
        Wait(Modelling(subject), model_time(), ModelLate(approval), [
          canton.call(model(), subject),
        ]),
      )
    _, Open(..) -> Error(AlreadyOpen)
    Modelling(_), Modelled(_, Ok("approve")) -> Ok(End(Approved("model"), []))
    Modelling(subject), Modelled(approval, _)
    | Modelling(subject), ModelLate(approval)
    -> Ok(to_person(approval, subject))
    // Too late: a person has it. Nothing moves.
    WithPerson(subject, reminders), Modelled(approval, _) ->
      Ok(
        Wait(
          WithPerson(subject, reminders),
          person_time(),
          Overdue(approval),
          [],
        ),
      )
    WithPerson(_, reminders), Overdue(_) if reminders >= 3 ->
      Error(NoMoreReminders)
    WithPerson(subject, reminders), Overdue(approval) ->
      Ok(
        Wait(
          WithPerson(subject, reminders + 1),
          person_time(),
          Overdue(approval),
          [
            canton.announce(overdue(), approval),
          ],
        ),
      )
    WithPerson(..), Verdict(_, by, True) -> Ok(End(Approved(by), []))
    WithPerson(..), Verdict(_, by, False) -> Ok(End(Rejected(by), []))
    _, _ -> Error(Unexpected)
  }
}

pub fn after(
  _state: State,
  command: Command,
) -> Result(List(canton.Effect(Command)), Refusal) {
  case command {
    Open(..) -> Error(AlreadyOpen)
    Modelled(..) -> Ok([])
    ModelLate(_) | Verdict(..) | Overdue(_) -> Error(Unexpected)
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
      canton.on_result(model(), fn(partition, _subject, came) {
        Modelled(contract.partition_text(partition), result_of(came))
      }),
    ],
  )
}

/// What the model says of a subject: "approve" approves it, "unsure" is an
/// uncertain result, anything else is said back.
pub fn model_says(
  _id: contract.Id,
  subject: String,
) -> Result(String, Uncertain) {
  case subject {
    "unsure" -> Error(Uncertain("no reply"))
    "fine" -> Ok("approve")
    other -> Ok("doubt:" <> int.to_string(string.length(other)))
  }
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
