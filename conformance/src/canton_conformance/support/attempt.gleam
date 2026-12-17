//// Test support: a workflow whose commands answer at different times. An
//// attempt, one partition per attempt, starts and waits for its window
//// with a number of tries: the start is answered when the attempt next
//// rests. A wrong code inside the window is answered at once, with the
//// tries left, while the attempt keeps waiting on the same window; the
//// right code, or the last wrong one, rests it; the window that closes
//// rests it expired. A code after the window is refused by its time.

import canton
import canton/contract.{type Inbox}
import canton/storage.{type Storage}
import canton/workflow.{
  type Answering, type Next, type Run, AnswerAtRest, AnswerNow, Keep, Rest, Wait,
}
import canton_conformance/support/codecs
import gleam/order
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

pub type Attempt {
  Idle
  /// Waiting for a code until `until`, with `left` tries.
  Pending(until: Timestamp, left: Int)
  SignedIn
  Locked
  Expired
}

pub type AttemptCommand {
  /// Start, with a window of `minutes` and `tries` tries.
  Start(attempt: String, minutes: Int, tries: Int)
  Guess(attempt: String, code: String)
}

/// What an attempt arms: the end of its window.
pub type AttemptTimer {
  Window
}

pub type AttemptRefusal {
  AlreadyStarted
  NotPending
  Closed(at: Timestamp)
}

/// The code an attempt takes.
pub const code = "1234"

pub fn attempts() -> Inbox(AttemptCommand, Attempt, AttemptRefusal) {
  contract.inbox(
    of: contract.name("attempt"),
    commands: codecs.term(),
    key: fn(command: AttemptCommand) { contract.partition(command.attempt) },
  )
  |> contract.answering(codecs.term())
  |> contract.refusing(codecs.term())
}

fn pending(until: Timestamp, left: Int) -> Next(Attempt, AttemptTimer) {
  Wait(
    Pending(until:, left:),
    until: workflow.deadline(at: until, fires: Window),
    effects: [],
  )
}

fn decide(
  state: Attempt,
  at: Timestamp,
  command: AttemptCommand,
) -> Result(Answering(Attempt, AttemptTimer), AttemptRefusal) {
  case state, command {
    Idle, Start(minutes:, tries:, ..) ->
      Ok(
        AnswerAtRest(pending(
          timestamp.add(at, duration.minutes(minutes)),
          tries,
        )),
      )
    _, Start(..) -> Error(AlreadyStarted)
    Pending(until:, left:), Guess(code: guessed, ..) ->
      case timestamp.compare(at, until), guessed == code, left {
        order.Gt, _, _ -> Error(Closed(until))
        _, True, _ -> Ok(AnswerAtRest(Rest(SignedIn, [])))
        _, False, 1 -> Ok(AnswerAtRest(Rest(Locked, [])))
        _, False, _ -> Ok(AnswerNow(Keep(Pending(until:, left: left - 1), [])))
      }
    _, Guess(..) -> Error(NotPending)
  }
}

fn fire(
  state: Attempt,
  _at: Timestamp,
  timer: AttemptTimer,
) -> Result(Next(Attempt, AttemptTimer), String) {
  case state, timer {
    Pending(..), Window -> Ok(Rest(Expired, []))
    _, Window -> Ok(Keep(state, []))
  }
}

pub fn initial() -> fn(contract.Partition) -> Run(Attempt, AttemptTimer) {
  workflow.resting(fn(_) { Idle })
}

/// An attempt's answer: where it stands.
pub fn attempt(
  storage: Storage(
    Run(Attempt, AttemptTimer),
    AttemptCommand,
    workflow.Moved(Attempt, AttemptTimer),
  ),
) -> workflow.Defined(
  Attempt,
  AttemptCommand,
  AttemptTimer,
  Attempt,
  AttemptRefusal,
) {
  canton.context(
    named: contract.name("attempt"),
    storage:,
    evolve: workflow.evolve,
  )
  |> canton.accepts_answering(
    attempts(),
    decide: workflow.deciding(decide),
    answer: fn(_command, run: Run(Attempt, AttemptTimer), _changes) {
      run.state
    },
  )
  |> canton.timers(codec: codecs.term(), fire: workflow.reacting(fire))
}
