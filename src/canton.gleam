//// What an author writes a context's rules with: a `Decider` (pure
//// `decide`, `react` and `evolve`), the `Decision`s and `Reaction`s it
//// answers and the `Effect`s they ask for, and a `Definition` that puts
//// the rules together with a `Storage` (see `canton/storage`), the inbox
//// it accepts commands through (see `canton/contract`), the codec of its
//// signals, what it answers, and what it hears from others. Every outcome
//// of a command is an `Answer`.
////
//// A context has two kinds of input. A **command** is public: an inbox
//// carries it, a caller sends it, another context tells or asks it, and
//// `decide` may refuse it. A **signal** is the context's own: a timer
//// coming due, the answer to an ask it made, the result of a call it made,
//// a fact it heard. No inbox carries a signal, so nothing can send one;
//// and nobody is owed a refusal of one: `react` takes it, or sets it aside
//// for a person when the context cannot take it (a fact that contradicts
//// its state), which parks it at once.
//// Both are given the time of their turn, read once from the backend's
//// clock.
////
//// Running contexts is `canton/system`'s: a plan of definitions, started
//// on a backend, sent commands, and stepped through its deliveries and
//// timers.

import canton/contract.{
  type Codec, type DecodeError, type Envelope, type Inbox, type Name,
  type NotDone, type Outside, type Partition, type Reply, type Topic, Envelope,
}
import canton/internal/effect
import canton/internal/rules
import canton/storage.{type Storage}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/timestamp.{type Timestamp}

/// A context's pure rules: `decide` says what a command does to a state,
/// and may refuse it; `react` says what a signal does to it, or sets it
/// aside for a person; `evolve` applies one change. Each decision is given the time
/// of its turn. None of them performs anything.
pub type Decider(state, command, signal, change, refusal) {
  Decider(
    decide: fn(state, Timestamp, command) -> Decision(change, signal, refusal),
    react: fn(state, Timestamp, signal) -> Reaction(change, signal),
    evolve: fn(state, change) -> state,
  )
}

/// What `decide` answers for one command.
pub type Decision(change, timer, refusal) {
  /// The changes to apply and the effects to perform, in one commit, and
  /// the command answered in it.
  Accept(changes: List(change), effects: List(Effect(timer)))
  /// The changes to apply and the effects to perform, in one commit, and
  /// the command's answer owed: a later turn of the same partition, a
  /// `decide` or a `react`, settles it (`settle`, `settle_all`). The command
  /// is the name of the answer owed; the state keeps what the context needs
  /// to settle it. Owed to nobody when the command was told: it is applied,
  /// and nothing is owed.
  Owe(changes: List(change), effects: List(Effect(timer)))
  /// A decided "no". Recorded, and sent, when it is owed: to the sender of
  /// a direct command, or to an asker. A told command refused writes
  /// nothing: it is parked, and decided again when a person retries it.
  Refuse(refusal)
}

/// What `react` answers for one signal.
pub type Reaction(change, timer) {
  /// Taken: the changes to apply and the effects to perform, in one commit.
  Reaction(changes: List(change), effects: List(Effect(timer)))
  /// Not taken: the context cannot take it, `because`. Nothing is written,
  /// and it is parked at once for a person, with no tries and no pauses;
  /// the later lines of its partition wait behind it, for this context.
  SetAside(because: String)
}

/// The reaction of a context that has no signals: nothing.
pub fn no_reaction(
  _state: state,
  _at: Timestamp,
  _signal: signal,
) -> Reaction(change, signal) {
  Reaction([], [])
}

/// Something a decision asks the library to do once its turn commits.
/// Effects are pure data: they hold no function, and two equal effects
/// compare equal with `==`.
pub opaque type Effect(signal) {
  Effect(data: effect.Effect(signal))
}

/// Internal: an effect as the library reads it.
@internal
pub fn effect_data(effect: Effect(signal)) -> effect.Effect(signal) {
  effect.data
}

/// Announce a fact to whoever listens.
pub fn announce(topic: Topic(fact), fact: fact) -> Effect(signal) {
  Effect(effect.Announce(
    of: contract.topic_name(topic),
    kind: contract.topic_kind(topic),
    body: contract.topic_codec(topic).encode(fact),
  ))
}

/// Tell another context to do something; no answer comes back.
pub fn tell(
  to: Inbox(other, answer, refusal),
  command: other,
) -> Effect(signal) {
  let #(name, partition, body) = addressed(to, command)
  Effect(effect.Tell(to: name, partition:, body:))
}

/// Ask another context. Its answer, or its refusal, comes back as the
/// signal this context declared for that inbox (`on_answer`): a turn that
/// asks an inbox it declared no hearing for is a defect of the rules, and
/// writes nothing.
pub fn ask(
  to: Inbox(other, answer, refusal),
  command: other,
) -> Effect(signal) {
  let #(name, partition, body) = addressed(to, command)
  Effect(effect.Ask(to: name, partition:, body:))
}

fn addressed(
  inbox: Inbox(other, answer, refusal),
  command: other,
) -> #(contract.Name, contract.Partition, String) {
  #(
    contract.inbox_name(inbox),
    contract.inbox_key(inbox)(command),
    contract.inbox_commands(inbox).encode(command),
  )
}

/// Arm `timer` in this partition to fire at the instant `at`, by the
/// backend's clock. A timer is its value: arming an equal timer again
/// replaces its instant, and two different values are two timers. An
/// instant already past fires as soon as the timer is taken. Only a
/// context that declared timers of this type (`timers`) can be completed
/// with this effect.
pub fn arm(at at: Timestamp, timer timer: timer) -> Effect(timer) {
  Effect(effect.Arm(at:, timer:))
}

/// Stop `timer`. Disarming a timer that is not armed does nothing.
pub fn disarm(timer: timer) -> Effect(timer) {
  Effect(effect.Disarm(timer:))
}

/// Call the outside. Its result comes back as the signal this context
/// declared for that outside (`on_result`): a turn that calls an outside it
/// declared no hearing for is a defect of the rules, and writes nothing.
pub fn call(
  outside: Outside(input, output, failure),
  input: input,
) -> Effect(signal) {
  Effect(effect.Call(
    outside: contract.outside_called(outside),
    body: contract.outside_input(outside).encode(input),
  ))
}

/// Answer, in this turn, the earliest answer this partition owes to a
/// command equal to `command` (compared as values, with `==`, as timers
/// are), with what the context answers it (`context`'s `answer`), of the
/// state as loaded for that command once this turn's changes are saved, and
/// of this turn's changes. Settling with nothing owed to an equal command
/// does nothing. `own` must be the context's own inbox, and `command` one
/// of the turn's partition: otherwise the turn is a defect of the rules,
/// and writes nothing.
pub fn settle(
  own: Inbox(command, answer, refusal),
  command: command,
) -> Effect(signal) {
  let #(name, partition, body) = addressed(own, command)
  Effect(effect.Settle(of: name, partition:, body:))
}

/// Answer, in this turn, every answer this partition owes, each as `settle`
/// answers one.
pub fn settle_all() -> Effect(signal) {
  Effect(effect.SettleAll)
}

/// What a context answers for one command sent to it.
pub type Answer(answer, refusal) {
  /// Applied: its changes, its effects and its record are written, with
  /// its answer, so the same id answers the same again. Whoever sent it
  /// hears this answer, and so does whoever asked it.
  Applied(answer: answer)
  /// Applied: its changes and its effects are written, and its answer is
  /// owed. Send the same id again to hear it once a later turn settled it:
  /// `Owed` until then, `Applied` from then on.
  Owed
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

/// The command type of a context that accepts nothing: it has no value,
/// so no command can be written for it, nor sent to it.
pub type NoCommand

/// The timer type of a context that declared no timers: it has no value,
/// so nothing can arm one.
pub type NoTimer

/// What a definition declared: the command type it accepts (`NoCommand`
/// until it accepts an inbox's) and the timer type it arms (`NoTimer`
/// until it declares timers). It has no value.
pub type Declared(command, timer)

/// A context as it is being defined: where its states are kept, how a
/// change moves one, and the capabilities it declared, each with the
/// function it needs. `command` and `timer` are the types its storage and
/// its rules use; `declared` is what it declared (`Declared`).
pub opaque type Definition(
  state,
  change,
  command,
  timer,
  answer,
  refusal,
  declared,
) {
  Definition(
    name: Name,
    storage: Storage(state, command, change),
    evolve: fn(state, change) -> state,
    accepts: Option(Accepting(state, change, command, timer, answer, refusal)),
    hears: List(rules.Hearing(fn(state, Timestamp) -> Reaction(change, timer))),
    timers: Option(Timing(state, change, timer)),
  )
}

/// A complete definition: it declared the command type it accepts and the
/// timer type it arms, so what its rules use is what it declared. What
/// `system.add` takes.
pub type Defined(state, change, command, timer, answer, refusal) =
  Definition(
    state,
    change,
    command,
    timer,
    answer,
    refusal,
    Declared(command, timer),
  )

type Accepting(state, change, command, timer, answer, refusal) {
  Accepting(
    inbox: Inbox(command, answer, refusal),
    decide: fn(state, Timestamp, command) -> Decision(change, timer, refusal),
    answer: fn(command, state, List(change)) -> answer,
  )
}

type Timing(state, change, timer) {
  Timing(
    codec: Codec(timer),
    fire: fn(state, Timestamp, timer) -> Reaction(change, timer),
  )
}

/// Start defining a context: its name, where its states are kept, and how
/// a change moves a state. It accepts nothing, hears nothing and arms
/// nothing until a capability says so: `accepts` (or `accepts_answering`),
/// `hears` and `timers`, in any order.
pub fn context(
  named name: Name,
  storage storage: Storage(state, command, change),
  evolve evolve: fn(state, change) -> state,
) -> Definition(
  state,
  change,
  command,
  timer,
  Nil,
  Nil,
  Declared(NoCommand, NoTimer),
) {
  Definition(name:, storage:, evolve:, accepts: None, hears: [], timers: None)
}

/// It accepts the commands of `inbox`, which answers nothing, and decides
/// each with `decide`. At most once: a context accepts one inbox, which
/// must carry its name.
pub fn accepts(
  definition: Definition(
    state,
    change,
    command,
    timer,
    Nil,
    Nil,
    Declared(NoCommand, timing),
  ),
  inbox: Inbox(command, Nil, refusal),
  decide decide: fn(state, Timestamp, command) ->
    Decision(change, timer, refusal),
) -> Definition(
  state,
  change,
  command,
  timer,
  Nil,
  refusal,
  Declared(command, timing),
) {
  accepts_answering(definition, inbox, decide:, answer: fn(_, _, _) { Nil })
}

/// It accepts the commands of `inbox`, decides each with `decide`, and
/// answers an accepted one with `answer`: a pure function of the command,
/// the state its changes lead to, and the changes, recorded with the
/// command and heard alike by whoever sent it and whoever asked it. A
/// refusal reaches an asker as the same typed refusal a direct caller
/// gets. At most once.
pub fn accepts_answering(
  definition: Definition(
    state,
    change,
    command,
    timer,
    Nil,
    Nil,
    Declared(NoCommand, timing),
  ),
  inbox: Inbox(command, answer, refusal),
  decide decide: fn(state, Timestamp, command) ->
    Decision(change, timer, refusal),
  answer answer: fn(command, state, List(change)) -> answer,
) -> Definition(
  state,
  change,
  command,
  timer,
  answer,
  refusal,
  Declared(command, timing),
) {
  let Definition(name:, storage:, evolve:, hears:, timers:, ..) = definition
  Definition(
    name:,
    storage:,
    evolve:,
    accepts: Some(Accepting(inbox:, decide:, answer:)),
    hears:,
    timers:,
  )
}

/// It hears `hearings`, each making a value of `heard`'s type, and takes
/// each with `react`, which may set it aside for a person when the context
/// cannot take it. Any number of times, each with its own type of what is
/// heard; one topic, inbox or outside heard twice does not start
/// (`system.HeardTwice`).
pub fn hears(
  definition: Definition(
    state,
    change,
    command,
    timer,
    answer,
    refusal,
    declared,
  ),
  hearings: List(Hearing(heard)),
  react react: fn(state, Timestamp, heard) -> Reaction(change, timer),
) -> Definition(state, change, command, timer, answer, refusal, declared) {
  let heard =
    list.map(hearings, fn(hearing) {
      rules.map_hearing(hearing.data, fn(heard) {
        fn(state, at) { react(state, at, heard) }
      })
    })
  Definition(..definition, hears: list.append(definition.hears, heard))
}

/// It arms timers of the type `codec` writes, each in its own partition,
/// and takes each that fires with `fire`. At most once. `codec` writes a
/// timer as the key of its row: it is the only codec of a timer.
pub fn timers(
  definition: Definition(
    state,
    change,
    command,
    timer,
    answer,
    refusal,
    Declared(accepting, NoTimer),
  ),
  codec codec: Codec(timer),
  fire fire: fn(state, Timestamp, timer) -> Reaction(change, timer),
) -> Definition(
  state,
  change,
  command,
  timer,
  answer,
  refusal,
  Declared(accepting, timer),
) {
  let Definition(name:, storage:, evolve:, accepts:, hears:, ..) = definition
  Definition(
    name:,
    storage:,
    evolve:,
    accepts:,
    hears:,
    timers: Some(Timing(codec:, fire:)),
  )
}

/// Define a context from a decider. Its name is its inbox's.
pub fn from_decider(
  decider decider: Decider(state, command, signal, change, refusal),
  storage storage: Storage(state, command, change),
  accepts inbox: Inbox(command, answer, refusal),
  signals signals: Codec(signal),
  answer answer: fn(command, state, List(change)) -> answer,
  hears hearings: List(Hearing(signal)),
) -> Defined(state, change, command, signal, answer, refusal) {
  context(named: contract.inbox_name(inbox), storage:, evolve: decider.evolve)
  |> accepts_answering(inbox, decide: decider.decide, answer:)
  |> hears(hearings, react: decider.react)
  |> timers(codec: signals, fire: decider.react)
}

/// Define a context that only listens.
pub fn listener(
  named name: Name,
  react react: fn(state, Timestamp, signal) -> Reaction(change, signal),
  evolve evolve: fn(state, change) -> state,
  storage storage: Storage(state, NoCommand, change),
  signals signals: Codec(signal),
  hears hearings: List(Hearing(signal)),
) -> Defined(state, change, NoCommand, signal, Nil, Nil) {
  context(named: name, storage:, evolve:)
  |> hears(hearings, react:)
  |> timers(codec: signals, fire: react)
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
  definition: Definition(state, change, command, timer, answer, refusal, d),
) -> Name {
  definition.name
}

/// Internal: the name of the inbox a definition accepts, if it accepts
/// one.
@internal
pub fn definition_inbox(
  definition: Definition(state, change, command, timer, answer, refusal, d),
) -> Option(Name) {
  option.map(definition.accepts, fn(accepting) {
    contract.inbox_name(accepting.inbox)
  })
}

/// Internal: what a definition hears, as the library reads it: each
/// message heard makes the reaction it is taken with.
@internal
pub fn definition_hears(
  definition: Definition(state, change, command, timer, answer, refusal, d),
) -> List(rules.Hearing(rules.Taking(state, command, timer, answer))) {
  let reacted = reacted(definition)
  list.map(definition.hears, fn(hearing) {
    rules.map_hearing(hearing, fn(reaction) {
      fn(state, at) { reacted(state, reaction(state, at)) }
    })
  })
}

/// Internal: a definition's rules, as the turn runs them.
@internal
pub fn definition_rules(
  definition: Definition(state, change, command, timer, answer, refusal, d),
) -> rules.Rules(state, command, timer, answer, refusal) {
  let saved = saved(definition)
  let settling = settling(definition)
  let reacted = reacted(definition)
  let hearings = definition.hears
  let decide = case definition.accepts {
    None -> fn(_state, _at, _command) { panic as accepts_nothing }
    Some(Accepting(decide:, answer:, ..)) -> fn(state, at, command) {
      case decide(state, at, command) {
        Refuse(refusal) -> rules.Refused(refusal)
        Accept(changes, effects) -> {
          let #(after, apply) = saved(state, changes)
          rules.Accepted(
            apply:,
            effects: list.map(effects, effect_data),
            answer: fn() { answer(command, after, changes) },
            settling: settling(changes),
          )
        }
        Owe(changes, effects) -> {
          let #(_, apply) = saved(state, changes)
          rules.Owing(
            apply:,
            effects: list.map(effects, effect_data),
            settling: settling(changes),
          )
        }
      }
    }
  }
  let #(timer_codec, fire) = case definition.timers {
    None -> #(
      contract.Codec(encode: fn(_) { panic as arms_nothing }, decode: fn(_) {
        Error(contract.DecodeError(arms_nothing))
      }),
      fn(_state, _at, _timer) { panic as arms_nothing },
    )
    Some(Timing(codec:, fire:)) -> #(codec, fn(state, at, timer) {
      reacted(state, fire(state, at, timer))
    })
  }
  let #(commands, key, answers, refusals) = case definition.accepts {
    None -> #(never(), fn(_) { panic as accepts_nothing }, never(), never())
    Some(Accepting(inbox:, ..)) -> #(
      contract.inbox_commands(inbox),
      contract.inbox_key(inbox),
      contract.inbox_answers(inbox),
      contract.inbox_refusals(inbox),
    )
  }
  rules.Rules(
    name: definition.name,
    addressable: option.is_some(definition.accepts),
    commands:,
    key:,
    timers: timer_codec,
    answers:,
    refusals:,
    runs_on: definition.storage.runs_on,
    load: definition.storage.load,
    decide:,
    fire:,
    asks: list.filter_map(hearings, fn(hearing) {
      case hearing {
        rules.OnReply(from: rules.Asked(inbox), ..) -> Ok(inbox)
        _ -> Error(Nil)
      }
    }),
    calls: list.filter_map(hearings, fn(hearing) {
      case hearing {
        rules.OnReply(from: rules.Called(outside), ..) -> Ok(outside)
        _ -> Error(Nil)
      }
    }),
  )
}

const accepts_nothing = "the context accepts no command"

/// The codec of what a context that accepts nothing never writes nor
/// reads.
fn never() -> Codec(a) {
  contract.Codec(encode: fn(_) { panic as accepts_nothing }, decode: fn(_) {
    Error(contract.DecodeError(accepts_nothing))
  })
}

const arms_nothing = "the context declared no timers"

/// The state `changes` lead to, evolved in the turn's decision so that a
/// crash in `evolve` writes nothing, and its save.
fn saved(
  definition: Definition(state, change, command, timer, answer, refusal, d),
) -> fn(state, List(change)) ->
  #(state, fn(storage.Turn) -> Result(Nil, storage.SaveError)) {
  fn(state, changes) {
    let after = list.fold(changes, state, definition.evolve)
    #(after, fn(turn) {
      definition.storage.save(
        turn,
        storage.Changed(before: state, changes:, after:),
      )
    })
  }
}

/// What a turn answers a command owed before and settled in it.
fn settling(
  definition: Definition(state, change, command, timer, answer, refusal, d),
) -> fn(List(change)) -> rules.Settling(state, command, answer) {
  fn(changes) {
    fn(owed, loaded) {
      case definition.accepts {
        Some(Accepting(answer:, ..)) -> answer(owed, loaded, changes)
        None -> panic as accepts_nothing
      }
    }
  }
}

/// A reaction as the turn writes it.
fn reacted(
  definition: Definition(state, change, command, timer, answer, refusal, d),
) -> fn(state, Reaction(change, timer)) ->
  rules.Reacted(state, command, timer, answer) {
  let saved = saved(definition)
  let settling = settling(definition)
  fn(state, reaction) {
    case reaction {
      Reaction(changes, effects) -> {
        let #(_, apply) = saved(state, changes)
        rules.Reacted(
          apply:,
          effects: list.map(effects, effect_data),
          settling: settling(changes),
        )
      }
      SetAside(because) -> rules.SetAside(because)
    }
  }
}

/// Something a context hears from others, as its own signal.
pub opaque type Hearing(signal) {
  Hearing(data: rules.Hearing(signal))
}

/// Where an edge starts reading its topic: from the topic's first fact, or
/// from the moment the edge was first started. The start of an edge from
/// now is kept in the listener's store by the first start that meets the
/// edge; every later start keeps it.
pub type Start {
  FromBeginning
  FromNow
}

/// What a context hears of a topic, as its own signals: each fact, in its
/// envelope, makes a list of signals, each with the partition it runs in.
/// Hearing a topic makes the context a listener of the topic's owner: the
/// system's edges are the union of these hearings, and each starts where
/// `from` says. A fact that makes no signal is ignored: its line settles
/// with no turn and nothing recorded. Each signal runs in a turn of its
/// own, under an id derived from the fact's line, the listener and its
/// partition, so each applies once however often the line is delivered.
/// The list must name a partition at most once, and must say the same of
/// the same fact every time.
pub fn on_fact(
  topic: Topic(fact),
  from from: Start,
  as_signals as_signals: fn(Envelope(fact)) -> List(#(Partition, signal)),
) -> Hearing(signal) {
  Hearing(
    rules.OnFact(
      of: contract.topic_name(topic),
      kind: contract.topic_kind(topic),
      from_now: from == FromNow,
      as_signals: fn(envelope: Envelope(String)) {
        contract.topic_codec(topic).decode(envelope.fact)
        |> result.map(fn(fact) {
          as_signals(Envelope(
            fact:,
            from: envelope.from,
            at: envelope.at,
            position: envelope.position,
          ))
        })
      },
    ),
  )
}

/// The answer to something this context asked of the inbox `to`, as its
/// own signal: what it asked, and what came back: the answer, the asked
/// context's own typed refusal, or that a person passed the ask over where
/// it was parked, who and why. The signal runs in the partition that
/// asked, under an id derived from the answer's line. Declaring it is what
/// lets this context ask `to`.
pub fn on_answer(
  to: Inbox(other, answer, refusal),
  as_signal: fn(other, Reply(answer, refusal)) -> signal,
) -> Hearing(signal) {
  on_reply(
    rules.Asked(contract.inbox_name(to)),
    contract.inbox_commands(to),
    contract.inbox_answers(to).decode,
    contract.inbox_refusals(to).decode,
    as_signal,
  )
}

/// The result of a call of `outside`, as this context's own signal, heard
/// as the answer to an ask is: what it called with, and what came back:
/// the output (`Answered`); or that it did not come to its output
/// (`Refused`): the outside's own typed failure, when it certainly did not
/// perform the call, or its uncertainty, which the rules decide the
/// meaning of; or that a person passed the call over (`PassedOver`). The
/// result is stored before it is delivered, so a retry delivers the same
/// result without calling again. The signal runs in the partition that
/// called. Declaring it is what lets this context call `outside`, and a
/// system starts only if someone performs it (`system.performs`).
pub fn on_result(
  outside: Outside(input, output, failure),
  as_signal: fn(input, Reply(output, NotDone(failure))) -> signal,
) -> Hearing(signal) {
  on_reply(
    rules.Called(contract.outside_called(outside)),
    contract.outside_input(outside),
    contract.outside_output(outside).decode,
    fn(text) {
      case contract.not_done_from_text(text) {
        Ok(contract.Uncertain(reason)) -> Ok(contract.Uncertain(reason))
        Ok(contract.Failed(failure)) ->
          contract.outside_failures(outside).decode(failure)
          |> result.map(contract.Failed)
        Error(error) -> Error(error)
      }
    },
    as_signal,
  )
}

/// The reply of `from` to a line this context wrote with `carried`, read
/// with the codecs of what may come back.
fn on_reply(
  from: rules.Replier,
  carried: Codec(carried),
  answered: fn(String) -> Result(answer, DecodeError),
  refused: fn(String) -> Result(refusal, DecodeError),
  as_signal: fn(carried, Reply(answer, refusal)) -> signal,
) -> Hearing(signal) {
  Hearing(
    rules.OnReply(from:, as_signal: fn(body, came) {
      use carried <- result.try(carried.decode(body))
      use came <- result.map(case came {
        contract.Answered(answer) ->
          answered(answer) |> result.map(contract.Answered)
        contract.Refused(refusal) ->
          refused(refusal) |> result.map(contract.Refused)
        contract.PassedOver(by:, because:) ->
          Ok(contract.PassedOver(by:, because:))
      })
      as_signal(carried, came)
    }),
  )
}
