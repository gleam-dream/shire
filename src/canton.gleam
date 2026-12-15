//// What an author writes a context's rules with: a `Decider` (pure
//// `decide` and `evolve`), the `Decision`s it answers and the `Effect`s
//// they ask for, and a `Definition` that puts the rules together with a
//// `Storage` (see `canton/storage`), a contract (see `canton/contract`) and
//// what the context hears from others. Every outcome of a command is an
//// `Answer`.
////
//// Running contexts is `canton/system`'s: a plan of definitions, started
//// on a backend, sent commands, and stepped through its deliveries and
//// timers.

import canton/contract.{
  type Answers, type Codec, type Inbox, type Name, type Outside, type Partition,
  type Topic, type Uncertain,
}
import canton/internal/effect
import canton/internal/rules
import canton/storage.{type Storage}
import gleam/list
import gleam/result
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

// A context.

/// A context as defined, before it is started: its name, its rules and its
/// storage, the commands it accepts and how its refusals are written, and
/// what it hears from others.
pub opaque type Definition(state, command, refusal) {
  Definition(
    name: Name,
    initial: state,
    accepts: Inbox(command),
    hears: List(Hearing(command)),
    rules: rules.Rules(state, command, refusal),
  )
}

/// Define a context. `initial` is the state of a partition nothing was
/// written to.
pub fn context(
  name name: Name,
  decider decider: Decider(state, command, change, refusal),
  storage storage: Storage(state, command, change),
  initial initial: state,
  accepts accepts: Inbox(command),
  refusals refusals: Codec(refusal),
  hears hears: List(Hearing(command)),
) -> Definition(state, command, refusal) {
  let decide = fn(state, command) {
    case decider.decide(state, command) {
      Defer(reason) -> rules.Deferred(reason)
      Refuse(refusal) -> rules.Refused(refusal)
      Accept(changes, effects) ->
        rules.Accepted(
          apply: fn(turn) {
            // Evolve first: a crash in `evolve` writes nothing, on any
            // storage, even one that does not evolve.
            let _ = list.fold(changes, state, decider.evolve)
            storage.save(turn, state, changes)
          },
          effects: list.map(effects, effect_data),
        )
    }
  }
  let rules =
    rules.Rules(
      name:,
      commands: contract.inbox_codec(accepts),
      key: contract.inbox_key(accepts),
      refusals:,
      load: storage.load,
      decide:,
    )
  Definition(name:, initial:, accepts:, hears:, rules:)
}

/// Internal: a definition's name.
@internal
pub fn definition_name(
  definition: Definition(state, command, refusal),
) -> Name {
  definition.name
}

/// Internal: the inbox a definition accepts commands through.
@internal
pub fn definition_accepts(
  definition: Definition(state, command, refusal),
) -> Inbox(command) {
  definition.accepts
}

/// Internal: what a definition hears, as the library reads it.
@internal
pub fn definition_hears(
  definition: Definition(state, command, refusal),
) -> List(rules.Hearing(command)) {
  list.map(definition.hears, fn(hearing) { hearing.data })
}

/// Internal: a definition's rules, as the turn runs them.
@internal
pub fn definition_rules(
  definition: Definition(state, command, refusal),
) -> rules.Rules(state, command, refusal) {
  definition.rules
}

/// Something a context hears from others, as its own command.
pub opaque type Hearing(command) {
  Hearing(data: rules.Hearing(command))
}

/// What a context hears from others, as its own command. Hearing a topic
/// makes the context a listener of the topic's owner: the system's edges
/// are the union of these hearings.
pub fn on_fact(
  topic: Topic(fact),
  as_command: fn(fact) -> command,
) -> Hearing(command) {
  Hearing(
    rules.OnFact(
      of: contract.topic_name(topic),
      kind: contract.topic_kind(topic),
      version: contract.topic_version(topic),
      as_command: fn(body) {
        contract.topic_codec(topic).decode(body) |> result.map(as_command)
      },
    ),
  )
}

/// The answer to something this context asked, as its own command: the
/// partition that asked, what it asked, and what came back. Stored, but
/// not yet delivered: asks are not routed yet.
pub fn on_answer(
  to: Inbox(other),
  answers: Answers(answer, refusal),
  as_command: fn(Partition, other, Result(answer, refusal)) -> command,
) -> Hearing(command) {
  Hearing(
    rules.OnAnswer(
      to: contract.inbox_name(to),
      version: contract.inbox_version(to),
      as_command: fn(partition, asked, came) {
        use asked <- result.try(contract.inbox_codec(to).decode(asked))
        use came <- result.map(case came {
          Ok(answer) ->
            contract.answers_answer(answers).decode(answer) |> result.map(Ok)
          Error(refusal) ->
            contract.answers_refusal(answers).decode(refusal)
            |> result.map(Error)
        })
        as_command(partition, asked, came)
      },
    ),
  )
}

/// The result of an outside call, as this context's own command: the
/// partition that called, what it called with, and what came back.
/// Stored, but not yet delivered: outside calls are not made yet.
pub fn on_result(
  outside: Outside(input, output),
  as_command: fn(Partition, input, Result(output, Uncertain)) -> command,
) -> Hearing(command) {
  Hearing(
    rules.OnResult(
      outside: contract.outside_called(outside),
      as_command: fn(partition, input, came) {
        use input <- result.try(contract.outside_input(outside).decode(input))
        use came <- result.map(case came {
          Ok(output) ->
            contract.outside_output(outside).decode(output) |> result.map(Ok)
          Error(uncertain) -> Ok(Error(uncertain))
        })
        as_command(partition, input, came)
      },
    ),
  )
}
