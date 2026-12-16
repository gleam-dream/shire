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
import gleam/list
import gleam/time/timestamp.{type Timestamp}

/// What `decide` said of a command, with what it needs to be written: the
/// changes are held by `apply`, which folds `evolve` over the state as
/// loaded and saves, and by `answer`.
pub type Decided(state, command, timer, answer, refusal) {
  Accepted(
    apply: fn(Turn) -> Result(Nil, SaveError),
    effects: List(Effect(timer)),
    /// The answer to the command: computed in the turn, recorded, and sent
    /// to whoever asked.
    answer: fn() -> answer,
    settling: Settling(state, command, answer),
  )
  /// Applied, its answer owed: written by the turn that settles it.
  Owing(
    apply: fn(Turn) -> Result(Nil, SaveError),
    effects: List(Effect(timer)),
    settling: Settling(state, command, answer),
  )
  Refused(refusal: refusal)
}

/// The answer this turn writes for a command owed before, settled in it:
/// the context's `answer` of that command, of its state as loaded for it
/// once the turn's changes are saved, and of the turn's changes.
pub type Settling(state, command, answer) =
  fn(command, state) -> answer

/// What a reaction said of what was heard or of a timer that fired, with
/// what it needs to be written.
pub type Reacted(state, command, timer, answer) {
  Reacted(
    apply: fn(Turn) -> Result(Nil, SaveError),
    effects: List(Effect(timer)),
    settling: Settling(state, command, answer),
  )
  /// Set aside for a person, `because`: nothing is written.
  SetAside(because: String)
}

/// A reaction to one thing heard, ready to run on a state at the time of
/// its turn: what was heard is already in it, so nothing of its type is
/// left.
pub type Taking(state, command, timer, answer) =
  fn(state, Timestamp) -> Reacted(state, command, timer, answer)

/// A context's turn, as the turn reads it.
pub type Rules(state, command, timer, answer, refusal) {
  Rules(
    name: Name,
    /// Whether it has an inbox: a listener has none, and nothing tells or
    /// asks it.
    addressable: Bool,
    commands: Codec(command),
    key: fn(command) -> Partition,
    /// What an armed timer is written with: the key of its row.
    timers: Codec(timer),
    answers: Codec(answer),
    refusals: Codec(refusal),
    /// The kind of backend its storage runs on.
    runs_on: String,
    load: fn(Turn, Need(command)) -> Result(state, LoadError),
    decide: fn(state, Timestamp, command) ->
      Decided(state, command, timer, answer, refusal),
    /// What a timer that fired does.
    fire: fn(state, Timestamp, timer) -> Reacted(state, command, timer, answer),
    /// The inboxes whose answers the context hears: the only ones it may
    /// ask.
    asks: List(Name),
    /// The outside systems whose results the context hears: the only ones
    /// it may call.
    calls: List(String),
  )
}

/// Something a context hears from others, with every message still in the
/// text its codec wrote. What a message makes is `made`: the author's own
/// value, or, once the context's reaction is applied to it, a `Taking`.
pub type Hearing(made) {
  /// A fact of `of`'s topic `kind`.
  OnFact(
    of: Name,
    kind: String,
    /// Whether the edge starts where it was first started, not at the
    /// topic's first fact.
    from_now: Bool,
    /// What a fact makes, in its envelope, each with the partition it runs
    /// in.
    as_signals: fn(Envelope(String)) ->
      Result(List(#(Partition, made)), DecodeError),
  )
  /// The reply to a line this context wrote that is owed one, from
  /// `from`: what it makes of what the line carried and what came back.
  OnReply(
    from: Replier,
    as_signal: fn(String, Reply(String, String)) -> Result(made, DecodeError),
  )
}

/// A hearing whose every message makes what `with` makes of it.
pub fn map_hearing(hearing: Hearing(a), with: fn(a) -> b) -> Hearing(b) {
  case hearing {
    OnFact(of:, kind:, from_now:, as_signals:) ->
      OnFact(of:, kind:, from_now:, as_signals: fn(envelope) {
        case as_signals(envelope) {
          Ok(made) -> Ok(list.map(made, fn(one) { #(one.0, with(one.1)) }))
          Error(error) -> Error(error)
        }
      })
    OnReply(from:, as_signal:) ->
      OnReply(from:, as_signal: fn(body, came) {
        case as_signal(body, came) {
          Ok(made) -> Ok(with(made))
          Error(error) -> Error(error)
        }
      })
  }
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
