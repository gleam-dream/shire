//// A context's rules as the library runs them, with the author's types
//// erased to what a turn needs. `canton` builds them from a definition;
//// the turn and the system read them. This module imports nothing that
//// needs `canton`'s own types, so both can import it.

import canton/contract.{
  type Codec, type DecodeError, type Envelope, type Name, type Partition,
  type Reply,
}
import canton/internal/effect.{type Effect}
import canton/storage.{type LoadError, type Need, type SaveError, type Turn}
import gleam/time/timestamp.{type Timestamp}

/// What `decide` said of a command, with what it needs to be written: the
/// changes are held by `apply`, which folds `evolve` over the state as
/// loaded and saves, and by `answer`.
pub type Decided(state, command, signal, answer, refusal) {
  Accepted(
    apply: fn(Turn) -> Result(Nil, SaveError),
    effects: List(Effect(signal)),
    /// The answer to the command: computed in the turn, recorded, and sent
    /// to whoever asked.
    answer: fn() -> answer,
    settling: Settling(state, command, answer),
  )
  /// Applied, its answer owed: written by the turn that settles it.
  Owing(
    apply: fn(Turn) -> Result(Nil, SaveError),
    effects: List(Effect(signal)),
    settling: Settling(state, command, answer),
  )
  Refused(refusal: refusal)
}

/// The answer this turn writes for a command owed before, settled in it:
/// the context's `answer` of that command, of its state as loaded for it
/// once the turn's changes are saved, and of the turn's changes.
pub type Settling(state, command, answer) =
  fn(command, state) -> answer

/// What `react` said of a signal, with what it needs to be written.
pub type Reacted(state, command, signal, answer) {
  Reacted(
    apply: fn(Turn) -> Result(Nil, SaveError),
    effects: List(Effect(signal)),
    settling: Settling(state, command, answer),
  )
  /// Set aside for a person, `because`: nothing is written.
  SetAside(because: String)
}

/// A context's turn, as the turn reads it.
pub type Rules(state, command, signal, answer, refusal) {
  Rules(
    name: Name,
    /// Whether it has an inbox: a listener has none, and nothing tells or
    /// asks it.
    addressable: Bool,
    commands: Codec(command),
    key: fn(command) -> Partition,
    /// What an armed signal is written with.
    signals: Codec(signal),
    answers: Codec(answer),
    refusals: Codec(refusal),
    /// The kind of backend its storage runs on.
    runs_on: String,
    load: fn(Turn, Need(command)) -> Result(state, LoadError),
    decide: fn(state, Timestamp, command) ->
      Decided(state, command, signal, answer, refusal),
    react: fn(state, Timestamp, signal) ->
      Reacted(state, command, signal, answer),
    /// The inboxes whose answers the context hears: the only ones it may
    /// ask.
    asks: List(Name),
    /// The outside systems whose results the context hears: the only ones
    /// it may call.
    calls: List(String),
  )
}

/// Something a context hears from others, with every message still in the
/// text its codec wrote.
pub type Hearing(signal) {
  /// A fact of `of`'s topic `kind`.
  OnFact(
    of: Name,
    kind: String,
    /// Whether the edge starts where it was first started, not at the
    /// topic's first fact.
    from_now: Bool,
    /// The signals a fact makes, in its envelope, each with the partition
    /// it runs in.
    as_signals: fn(Envelope(String)) ->
      Result(List(#(Partition, signal)), DecodeError),
  )
  /// The reply to a line this context wrote that is owed one, from
  /// `from`: the signal of what the line carried and what came back.
  OnReply(
    from: Replier,
    as_signal: fn(String, Reply(String, String)) -> Result(signal, DecodeError),
  )
}

/// Who replies to a line owed a reply.
pub type Replier {
  /// The inbox an ask was written to, answering it.
  Asked(inbox: Name)
  /// The outside system a call was written to, its result stored as the
  /// call's reply: its output answered, its uncertainty refused, as
  /// written.
  Called(outside: String)
}
