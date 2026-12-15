//// One command's turn, written once above the backend port: in its
//// partition's turn, look up the id; if it was decided before, answer as
//// then; otherwise load, decide, evolve, save, write the effects and the
//// record, and commit. Anything that fails or crashes before the commit
//// writes nothing.

import canton/backend.{
  type Backend, type Ending, type Failure, type Line, type Session,
  type TimerChange, Commit, Line, Record, Rollback, WasApplied, WasRefused,
}
import canton/contract.{
  type Codec, type DecodeError, type Id, type Name, type Partition,
}
import canton/internal/effect.{type Effect}
import canton/storage.{
  type LoadError, type Need, type SaveError, type Turn, For, LoadFailed,
  Unreadable, Whole,
}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/time/timestamp

/// What `decide` said, with what it needs to be written: the changes are
/// held by `apply`, which folds `evolve` over the state as loaded and saves.
pub type Decided(command, refusal) {
  Accepted(
    apply: fn(Turn) -> Result(Nil, SaveError),
    effects: List(Effect(command)),
  )
  Refused(refusal: refusal)
  Deferred(reason: String)
}

/// A context's turn, as the turn reads it.
pub type Rules(state, command, refusal) {
  Rules(
    name: Name,
    commands: Codec(command),
    key: fn(command) -> Partition,
    refusals: Codec(refusal),
    load: fn(Turn, Need(command)) -> Result(state, LoadError),
    decide: fn(state, command) -> Decided(command, refusal),
  )
}

/// What a turn answers.
pub type Outcome(refusal) {
  WasAppliedNow
  WasRefusedNow(refusal: refusal)
  IdConflict
  NothingWritten(why: Unwritten)
  OutcomeUnknown(reason: String)
}

/// Why a turn wrote nothing.
pub type Unwritten {
  NotYet(reason: String)
  PartitionBusy
  StoreUnavailable
  CrashedWith(reason: String)
  DoesNotDecode(reason: String)
}

/// Why the rules ask for something a turn cannot do. Each is a defect of
/// the rules, and the same command does it again.
const answer_outside_an_ask =
  "an answer was given to a command that did not come from an ask"

const timer_of_another_partition =
  "a timer was armed with a command of another partition"

/// Run `command`, under `id`, in a turn of its partition.
pub fn run(
  backend: Backend,
  rules: Rules(state, command, refusal),
  id: Id,
  command: command,
) -> Outcome(refusal) {
  let addressed =
    rescue(fn() {
      #(rules.key(command), digest(rules.commands.encode(command)))
    })
  case addressed {
    Error(reason) -> NothingWritten(CrashedWith(reason))
    Ok(#(partition, digest)) -> {
      let ran =
        backend.turn(rules.name, partition, fn(session) {
          let #(ending, outcome) =
            in_turn(backend, rules, session, partition, id, digest, command)
          #(ending, to_dynamic(outcome))
        })
      case ran {
        Ok(outcome) -> from_dynamic(outcome)
        Error(failure) -> failed(failure)
      }
    }
  }
}

fn in_turn(
  backend: Backend,
  rules: Rules(state, command, refusal),
  session: Session,
  partition: Partition,
  id: Id,
  digest: String,
  command: command,
) -> #(Ending, Outcome(refusal)) {
  case session.recorded(id) {
    Error(failure) -> #(Rollback, failed(failure))
    Ok(Some(record)) if record.digest != digest -> #(Rollback, IdConflict)
    Ok(Some(Record(outcome: WasApplied, ..))) -> #(Rollback, WasAppliedNow)
    Ok(Some(Record(outcome: WasRefused(text), ..))) ->
      case rescue(fn() { rules.refusals.decode(text) }) {
        Ok(Ok(refusal)) -> #(Rollback, WasRefusedNow(refusal))
        Ok(Error(error)) -> #(Rollback, undecodable(error))
        Error(reason) -> #(Rollback, NothingWritten(CrashedWith(reason)))
      }
    Ok(None) -> {
      let turn =
        storage.open(
          context: rules.name,
          partition:,
          native: session.native,
          writable: True,
        )
      let record = fn(outcome) { Record(id:, digest:, outcome:) }
      case decide(rules, turn, command) {
        Error(unwritten) -> #(Rollback, NothingWritten(unwritten))
        Ok(Deferred(reason)) -> #(Rollback, NothingWritten(NotYet(reason)))
        Ok(Refused(refusal)) ->
          case rescue(fn() { rules.refusals.encode(refusal) }) {
            Error(reason) -> #(Rollback, NothingWritten(CrashedWith(reason)))
            Ok(text) -> #(
              Commit(record: record(WasRefused(text)), lines: [], timers: []),
              WasRefusedNow(refusal),
            )
          }
        Ok(Accepted(apply, effects)) ->
          case written(backend, rules, partition, id, effects) {
            Error(unwritten) -> #(Rollback, NothingWritten(unwritten))
            Ok(#(lines, timers)) ->
              case rescue(fn() { apply(turn) }) {
                Error(reason) -> #(
                  Rollback,
                  NothingWritten(CrashedWith(reason)),
                )
                Ok(Error(storage.SaveFailed(_))) -> #(
                  Rollback,
                  NothingWritten(StoreUnavailable),
                )
                Ok(Ok(Nil)) -> #(
                  Commit(record: record(WasApplied), lines:, timers:),
                  WasAppliedNow,
                )
              }
          }
      }
    }
  }
}

fn decide(
  rules: Rules(state, command, refusal),
  turn: Turn,
  command: command,
) -> Result(Decided(command, refusal), Unwritten) {
  use state <- result.try(load(rules, turn, For(command)))
  rescue(fn() { rules.decide(state, command) })
  |> result.map_error(CrashedWith)
}

fn load(
  rules: Rules(state, command, refusal),
  turn: Turn,
  need: Need(command),
) -> Result(state, Unwritten) {
  case rescue(fn() { rules.load(turn, need) }) {
    Ok(Ok(state)) -> Ok(state)
    Ok(Error(LoadFailed(_))) -> Error(StoreUnavailable)
    Ok(Error(Unreadable(reason))) -> Error(DoesNotDecode(reason))
    Error(reason) -> Error(CrashedWith(reason))
  }
}

/// The effects as outbox lines and timer changes, in order.
fn written(
  backend: Backend,
  rules: Rules(state, command, refusal),
  partition: Partition,
  id: Id,
  effects: List(Effect(command)),
) -> Result(#(List(Line), List(TimerChange)), Unwritten) {
  let now = backend.now()
  list.try_fold(effects, #([], []), fn(written, effect) {
    let #(lines, timers) = written
    let line = fn(message) {
      Ok(#([Line(cause: id, message:), ..lines], timers))
    }
    case effect {
      effect.Announce(of, kind, version, about, body) ->
        line(backend.Fact(of:, kind:, version:, about:, body:))
      effect.Tell(to, version, partition, body) ->
        line(backend.Tell(to:, version:, partition:, body:))
      effect.Ask(to, version, partition, body) ->
        line(backend.Ask(to:, version:, partition:, body:))
      effect.Call(outside, body) -> line(backend.Call(outside:, body:))
      effect.Answer(_) -> Error(CrashedWith(answer_outside_an_ask))
      effect.Disarm(key) -> Ok(#(lines, [backend.Disarm(key:), ..timers]))
      effect.Arm(key, after, command) ->
        case
          rescue(fn() { #(rules.key(command), rules.commands.encode(command)) })
        {
          Error(reason) -> Error(CrashedWith(reason))
          Ok(#(its, _)) if its != partition ->
            Error(CrashedWith(timer_of_another_partition))
          Ok(#(_, body)) -> {
            let due = timestamp.add(now, after)
            let arm = backend.Arm(key:, due:, body:, cause: id)
            Ok(#(lines, [arm, ..timers]))
          }
        }
    }
  })
  |> result.map(fn(written) {
    #(list.reverse(written.0), list.reverse(written.1))
  })
}

/// A query: the partition's state as committed, outside any turn.
pub fn read(
  backend: Backend,
  rules: Rules(state, command, refusal),
  partition: Partition,
) -> Result(state, LoadError) {
  let turn =
    storage.open(
      context: rules.name,
      partition:,
      native: backend.query(rules.name, partition),
      writable: False,
    )
  case rescue(fn() { rules.load(turn, Whole) }) {
    Ok(loaded) -> loaded
    Error(reason) -> Error(LoadFailed("the load crashed: " <> reason))
  }
}

fn undecodable(error: DecodeError) -> Outcome(refusal) {
  NothingWritten(DoesNotDecode(error.reason))
}

fn failed(failure: Failure) -> Outcome(refusal) {
  case failure {
    backend.LockNotTaken -> NothingWritten(PartitionBusy)
    backend.StoreDown(_) -> NothingWritten(StoreUnavailable)
    backend.OutcomeUnknown(reason) -> OutcomeUnknown(reason)
    backend.TurnCrashed(reason) -> NothingWritten(CrashedWith(reason))
  }
}

// Foreign functions.

/// The outcome is carried through the port as a `Dynamic` and read back
/// right after, as the type it was put in as.
@external(erlang, "canton_ffi", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "canton_ffi", "identity")
fn from_dynamic(value: Dynamic) -> a

@external(erlang, "canton_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)

@external(erlang, "canton_ffi", "digest")
fn digest(text: String) -> String
