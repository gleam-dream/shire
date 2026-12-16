//// A context's rules as the library runs them, with the author's types
//// erased to what a turn needs. `canton` builds them from a definition;
//// the turn and the system read them. This module imports nothing that
//// needs `canton`'s own types, so both can import it.

import canton/contract.{
  type Codec, type DecodeError, type Name, type Partition, type Reply,
}
import canton/internal/effect.{type Effect}
import canton/storage.{type LoadError, type Need, type SaveError, type Turn}
import gleam/option.{type Option}

/// What `decide` said, with what it needs to be written: the changes are
/// held by `apply`, which folds `evolve` over the state as loaded and saves,
/// and by `answer`.
pub type Decided(command, answer, refusal) {
  Accepted(
    apply: fn(Turn) -> Result(Nil, SaveError),
    effects: List(Effect(command)),
    /// The answer to the command: computed in the turn, recorded, and sent
    /// to whoever asked.
    answer: fn() -> answer,
  )
  Refused(refusal: refusal)
  Deferred(reason: String)
}

/// A context's turn, as the turn reads it.
pub type Rules(state, command, answer, refusal) {
  Rules(
    name: Name,
    commands: Codec(command),
    key: fn(command) -> Partition,
    answers: Codec(answer),
    refusals: Codec(refusal),
    /// The kind of backend its storage runs on.
    runs_on: String,
    load: fn(Turn, Need(command)) -> Result(state, LoadError),
    decide: fn(state, command) -> Decided(command, answer, refusal),
    /// The inboxes, each at its version, whose answers the context hears:
    /// the only ones it may ask.
    asks: List(#(Name, Int)),
    /// The outside systems whose results the context hears: the only ones
    /// it may call.
    calls: List(String),
  )
}

/// Something a context hears from others, with every message still in the
/// text its codec wrote.
pub type Hearing(command) {
  /// A fact of `of`'s topic `kind` at `version`.
  OnFact(
    of: Name,
    kind: String,
    version: Int,
    /// The command a fact's body makes, or `None` if it is ignored.
    as_command: fn(String) -> Result(Option(command), DecodeError),
  )
  /// The answer to an ask of `to`'s inbox at `version`.
  OnAnswer(
    to: Name,
    version: Int,
    as_command: fn(Partition, String, Reply(String, String)) ->
      Result(command, DecodeError),
  )
  /// The result of a call of the outside system `outside`: its output
  /// answered, its uncertainty refused, as written.
  OnResult(
    outside: String,
    as_command: fn(Partition, String, Reply(String, String)) ->
      Result(command, DecodeError),
  )
}
