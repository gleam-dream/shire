//// What an author writes a context's rules with: a `Decider` (pure
//// `decide` and `evolve`), the `Decision`s it answers and the `Effect`s
//// they ask for, and a `Definition` that puts the rules together with a
//// `Storage` (see `canton/storage`), the inbox it accepts commands through
//// (see `canton/contract`), what it answers, and what it hears from others. Every outcome of a command is an
//// `Answer`.
////
//// Running contexts is `canton/system`'s: a plan of definitions, started
//// on a backend, sent commands, and stepped through its deliveries and
//// timers.

import canton/contract.{
  type Inbox, type Name, type Outside, type Partition, type Reply, type Topic,
  type Uncertain, Uncertain,
}
import canton/internal/effect
import canton/internal/rules
import canton/storage.{type Storage}
import gleam/list
import gleam/option.{type Option}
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
  /// A decided "no". Recorded, and sent, when it is owed: to the sender of
  /// a direct command, or to an asker. A delivery, a firing or a result
  /// refused writes nothing: it is parked, and decided again when a person
  /// retries it.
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
    body: contract.topic_codec(topic).encode(fact),
  ))
}

/// Tell another context to do something; no answer comes back.
pub fn tell(
  to: Inbox(other, answer, refusal),
  command: other,
) -> Effect(command) {
  let #(name, version, partition, body) = addressed(to, command)
  Effect(effect.Tell(to: name, version:, partition:, body:))
}

/// Ask another context. Its answer, or its refusal, comes back as the
/// command this context declared for that inbox (`on_answer`): a turn that
/// asks an inbox it declared no hearing for is a defect of the rules, and
/// writes nothing.
pub fn ask(
  to: Inbox(other, answer, refusal),
  command: other,
) -> Effect(command) {
  let #(name, version, partition, body) = addressed(to, command)
  Effect(effect.Ask(to: name, version:, partition:, body:))
}

fn addressed(
  inbox: Inbox(other, answer, refusal),
  command: other,
) -> #(contract.Name, Int, contract.Partition, String) {
  #(
    contract.inbox_name(inbox),
    contract.inbox_version(inbox),
    contract.inbox_key(inbox)(command),
    contract.inbox_commands(inbox).encode(command),
  )
}

/// Fire `command` in this partition after `after`. A timer is the command
/// it fires: arming the same command again replaces its due time, and two
/// different commands are two timers. The command must belong to this
/// partition.
pub fn arm(after: Duration, command: command) -> Effect(command) {
  Effect(effect.Arm(after:, command:))
}

/// Stop the timer that fires `command`. Disarming a command that is not
/// armed does nothing.
pub fn disarm(command: command) -> Effect(command) {
  Effect(effect.Disarm(command:))
}

/// Call the outside. Its result comes back as the command this context
/// declared for that outside (`on_result`): a turn that calls an outside it
/// declared no hearing for is a defect of the rules, and writes nothing.
pub fn call(outside: Outside(input, output), input: input) -> Effect(command) {
  Effect(effect.Call(
    outside: contract.outside_called(outside),
    body: contract.outside_input(outside).encode(input),
  ))
}

/// What a context answers for one command sent to it.
pub type Answer(answer, refusal) {
  /// Applied: its changes, its effects and its record are written, with
  /// its answer, so the same id answers the same again. Whoever sent it
  /// hears this answer, and so does whoever asked it.
  Applied(answer: answer)
  /// Refused by the rules. Sent directly, the refusal is recorded, so the
  /// same id answers the same refusal again.
  Refused(refusal)
  /// This id was used before for other content.
  Conflict
  /// Certain: nothing was written. Try again later with the same id.
  NotWritten(why: NotWritten)
  /// Not known: it may have been saved. Ask again with the same id.
  Unknown(why: Unknown)
}

/// Why it is not known whether a command was written. Asking again with
/// the same id answers what was.
pub type Unknown {
  /// The commit was sent and its reply never came: the commit may have
  /// been lost on its way, or only its reply on the way back. `detail`
  /// says what the store reported.
  CommitUnanswered(detail: String)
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
  /// something the turn cannot do, such as a tell or an ask of an inbox the
  /// system does not have (the reason names it): the same command does it
  /// again.
  Crashed(reason: String)
  /// A stored value or a recorded refusal did not decode.
  Undecodable(reason: String)
}

// A context.

/// A context as defined, before it is started: its rules, its storage, the
/// inbox it accepts commands through (which names it), what it answers an
/// accepted command with, and what it hears from others.
pub opaque type Definition(state, command, answer, refusal) {
  Definition(
    name: Name,
    version: Int,
    hears: List(Hearing(command)),
    rules: rules.Rules(state, command, answer, refusal),
  )
}

/// Define a context. Its name is its inbox's. `answer` is what an accepted
/// command answers: a pure function of the command, the state its changes
/// lead to, and the changes, recorded with the command and heard alike by
/// whoever sent it and whoever asked it. A refusal reaches an asker as the same typed
/// refusal a direct caller gets. A context whose inbox answers nothing
/// (`Nil`) answers with `no_answer`.
pub fn context(
  decider decider: Decider(state, command, change, refusal),
  storage storage: Storage(state, command, change),
  accepts accepts: Inbox(command, answer, refusal),
  answer answer: fn(command, state, List(change)) -> answer,
  hears hears: List(Hearing(command)),
) -> Definition(state, command, answer, refusal) {
  let decide = fn(state, command) {
    case decider.decide(state, command) {
      Defer(reason) -> rules.Deferred(reason)
      Refuse(refusal) -> rules.Refused(refusal)
      Accept(changes, effects) -> {
        // Evolved here, in the turn's decision: a crash in `evolve`
        // writes nothing.
        let after = list.fold(changes, state, decider.evolve)
        rules.Accepted(
          apply: fn(turn) {
            storage.save(turn, storage.Changed(before: state, changes:, after:))
          },
          effects: list.map(effects, effect_data),
          answer: fn() { answer(command, after, changes) },
        )
      }
    }
  }
  let name = contract.inbox_name(accepts)
  let rules =
    rules.Rules(
      name:,
      commands: contract.inbox_commands(accepts),
      key: contract.inbox_key(accepts),
      answers: contract.inbox_answers(accepts),
      refusals: contract.inbox_refusals(accepts),
      runs_on: storage.runs_on,
      load: storage.load,
      decide:,
      asks: list.filter_map(hears, fn(hearing) {
        case hearing.data {
          rules.OnAnswer(to:, version:, ..) -> Ok(#(to, version))
          _ -> Error(Nil)
        }
      }),
      calls: list.filter_map(hears, fn(hearing) {
        case hearing.data {
          rules.OnResult(outside:, ..) -> Ok(outside)
          _ -> Error(Nil)
        }
      }),
    )
  Definition(name:, version: contract.inbox_version(accepts), hears:, rules:)
}

/// The answer of a context whose inbox answers nothing.
pub fn no_answer(
  _command: command,
  _state: state,
  _changes: List(change),
) -> Nil {
  Nil
}

/// Internal: a definition's name.
@internal
pub fn definition_name(
  definition: Definition(state, command, answer, refusal),
) -> Name {
  definition.name
}

/// Internal: the version of the inbox a definition accepts commands
/// through.
@internal
pub fn definition_version(
  definition: Definition(state, command, answer, refusal),
) -> Int {
  definition.version
}

/// Internal: what a definition hears, as the library reads it.
@internal
pub fn definition_hears(
  definition: Definition(state, command, answer, refusal),
) -> List(rules.Hearing(command)) {
  list.map(definition.hears, fn(hearing) { hearing.data })
}

/// Internal: a definition's rules, as the turn runs them.
@internal
pub fn definition_rules(
  definition: Definition(state, command, answer, refusal),
) -> rules.Rules(state, command, answer, refusal) {
  definition.rules
}

/// Something a context hears from others, as its own command.
pub opaque type Hearing(command) {
  Hearing(data: rules.Hearing(command))
}

/// What a context hears from others, as its own command. Hearing a topic
/// makes the context a listener of the topic's owner: the system's edges
/// are the union of these hearings. A fact `as_command` makes `None` of is
/// ignored: its line settles with no turn and nothing recorded. It must
/// say the same of the same fact every time.
pub fn on_fact(
  topic: Topic(fact),
  as_command: fn(fact) -> Option(command),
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

/// The answer to something this context asked of the inbox `to`, as its
/// own command: the partition that asked, what it asked, and what came
/// back: the answer, the asked context's own typed refusal, or that a
/// person passed the ask over where it was parked, who and why. The command
/// must belong to the partition that asked, and runs there under an id
/// derived from the answer's line; it is not refusable: a refusal of it is
/// parked for a person. Declaring it is what lets this context ask `to`.
pub fn on_answer(
  to: Inbox(other, answer, refusal),
  as_command: fn(Partition, other, Reply(answer, refusal)) -> command,
) -> Hearing(command) {
  Hearing(
    rules.OnAnswer(
      to: contract.inbox_name(to),
      version: contract.inbox_version(to),
      as_command: fn(partition, asked, came) {
        use asked <- result.try(contract.inbox_commands(to).decode(asked))
        use came <- result.map(case came {
          contract.Answered(answer) ->
            contract.inbox_answers(to).decode(answer)
            |> result.map(contract.Answered)
          contract.Refused(refusal) ->
            contract.inbox_refusals(to).decode(refusal)
            |> result.map(contract.Refused)
          contract.PassedOver(by:, because:) ->
            Ok(contract.PassedOver(by:, because:))
        })
        as_command(partition, asked, came)
      },
    ),
  )
}

/// The result of a call of `outside`, as this context's own command, heard
/// as the answer to an ask is: the partition that called, what it called
/// with, and what came back: the output (`Answered`), the outside's
/// uncertainty (`Refused`), which the rules decide the meaning of, or that
/// a person passed the call over (`PassedOver`). The result is stored
/// before it is delivered, so a refusal of it parks for a person, and a
/// retry delivers the same result without calling again. The command must
/// belong to the partition that called. Declaring it is what lets this
/// context call `outside`, and a system starts only if someone performs it
/// (`system.performs`).
pub fn on_result(
  outside: Outside(input, output),
  as_command: fn(Partition, input, Reply(output, Uncertain)) -> command,
) -> Hearing(command) {
  Hearing(
    rules.OnResult(
      outside: contract.outside_called(outside),
      as_command: fn(partition, input, came) {
        use input <- result.try(contract.outside_input(outside).decode(input))
        use came <- result.map(case came {
          contract.Answered(output) ->
            contract.outside_output(outside).decode(output)
            |> result.map(contract.Answered)
          contract.Refused(reason) -> Ok(contract.Refused(Uncertain(reason)))
          contract.PassedOver(by:, because:) ->
            Ok(contract.PassedOver(by:, because:))
        })
        as_command(partition, input, came)
      },
    ),
  )
}
