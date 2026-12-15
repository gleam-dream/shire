//// canton turns a business area into an isolated context: pure decide and
//// evolve rules per partition, one transaction per command under a partition
//// lock, a transactional outbox, and timers, on a backend.
////
//// An author writes a `Decider` (pure rules), a `Storage` (see
//// `canton/storage`) and a contract (see `canton/contract`).

import canton/contract.{type Answers, type Inbox, type Outside, type Topic}
import canton/internal/effect
import gleam/time/duration.{type Duration}

/// A context's pure rules: `decide` says what a command does to a state,
/// `evolve` applies one change. Neither performs anything.
pub type Decider(state, command, change, refusal) {
  Decider(
    decide: fn(state, command) -> Decision(command, change, refusal),
    evolve: fn(state, change) -> state,
  )
}

/// What `decide` answers for one command.
pub type Decision(command, change, refusal) {
  /// The changes to apply and the effects to perform, in one commit.
  Accept(changes: List(change), effects: List(Effect(command)))
  /// A decided "no", recorded when an answer is owed.
  Refuse(refusal)
  /// Cannot be decided until something else arrives. Nothing is written.
  Defer(reason: String)
}

/// Something a decision asks the library to do once its turn commits.
/// Effects are pure data: they hold no function, and two equal effects
/// compare equal with `==`.
pub opaque type Effect(command) {
  Effect(data: effect.Effect(command))
}

/// Internal: an effect as the library reads it.
@internal
pub fn effect_data(effect: Effect(command)) -> effect.Effect(command) {
  effect.data
}

/// Announce a fact to whoever listens.
pub fn announce(topic: Topic(fact), fact: fact) -> Effect(command) {
  Effect(effect.Announce(
    of: contract.topic_name(topic),
    kind: contract.topic_kind(topic),
    version: contract.topic_version(topic),
    about: contract.topic_about(topic)(fact),
    body: contract.topic_codec(topic).encode(fact),
  ))
}

/// Tell another context to do something; no answer comes back.
pub fn tell(to: Inbox(other), command: other) -> Effect(command) {
  let #(name, version, partition, body) = addressed(to, command)
  Effect(effect.Tell(to: name, version:, partition:, body:))
}

/// Ask another context. Its answer comes back as the command the context
/// declared for this inbox (`on_answer`).
pub fn ask(to: Inbox(other), command: other) -> Effect(command) {
  let #(name, version, partition, body) = addressed(to, command)
  Effect(effect.Ask(to: name, version:, partition:, body:))
}

fn addressed(
  inbox: Inbox(other),
  command: other,
) -> #(contract.Name, Int, contract.Partition, String) {
  #(
    contract.inbox_name(inbox),
    contract.inbox_version(inbox),
    contract.inbox_key(inbox)(command),
    contract.inbox_codec(inbox).encode(command),
  )
}

/// Answer the ask this command came from. Outside an ask it is refused at
/// the turn, never silently dropped.
pub fn answer(
  answers: Answers(answer, refusal),
  value: answer,
) -> Effect(command) {
  Effect(effect.Answer(body: contract.answers_answer(answers).encode(value)))
}

/// Fire `command` in this partition after `after`. Arming a key again
/// replaces it.
pub fn arm(key: String, after: Duration, command: command) -> Effect(command) {
  Effect(effect.Arm(key:, after:, command:))
}

/// Stop the timer armed under `key`. Disarming a key that is not armed
/// does nothing.
pub fn disarm(key: String) -> Effect(command) {
  Effect(effect.Disarm(key:))
}

/// Call the outside. Its result comes back as the command the context
/// declared for this outside (`on_result`).
pub fn call(outside: Outside(input, output), input: input) -> Effect(command) {
  Effect(effect.Call(
    outside: contract.outside_called(outside),
    body: contract.outside_input(outside).encode(input),
  ))
}

/// What a context answers for one command sent to it.
pub type Answer(refusal) {
  /// Applied: its changes, its effects and its record are written.
  Applied
  /// Refused by the rules; the refusal is recorded, so the same id answers
  /// the same refusal again.
  Refused(refusal)
  /// This id was used before for other content.
  Conflict
  /// Certain: nothing was written. Try again later with the same id.
  NotWritten(why: NotWritten)
  /// Not known: it may have been saved. Ask again with the same id.
  Unknown(why: String)
}

/// Why nothing was written.
pub type NotWritten {
  /// The rules could not decide yet.
  Deferred(reason: String)
  /// The partition stayed locked.
  Busy
  /// The store did not answer before anything was sent.
  Unavailable
  /// The rules, the storage or a codec crashed, or the decision asked for
  /// something the turn cannot do: the same command does it again.
  Crashed(reason: String)
  /// A stored value or a recorded refusal did not decode.
  Undecodable(reason: String)
}
