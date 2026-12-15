//// One command's turn, written once above the backend port: in its
//// partition's turn, look up the id; if it was decided before, answer as
//// then; otherwise load, decide, evolve, save, write the effects and the
//// record, and commit. Anything that fails or crashes before the commit
//// writes nothing.

import canton.{
  type Answer, type NotWritten, Applied, Conflict, Crashed, Deferred, NotWritten,
  Refused, Unavailable, Undecodable, Unknown,
}
import canton/backend.{
  type Backend, type Ending, type Failure, type Line, type Session,
  type TimerChange, Armed, Commit, Line, Record, Rollback, WasApplied,
  WasRefused,
}
import canton/contract.{type DecodeError, type Id, type Partition}
import canton/internal/effect.{type Effect}
import canton/internal/rules.{
  type Decided, type Rules, Accepted, Deferred as Waits, Refused as Declined,
}
import canton/storage.{
  type LoadError, type Need, type Turn, For, LoadFailed, Unreadable, Whole,
}
import canton/work.{type TimerId}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/time/timestamp

/// Why the rules ask for something a turn cannot do. Each is a defect of
/// the rules, and the same command does it again.
const answer_outside_an_ask =
  "an answer was given to a command that did not come from an ask"

const timer_of_another_partition =
  "a timer was armed with a command of another partition"

const topic_of_another_context =
  "a fact was announced on a topic another context owns"

/// What firing a timer did.
pub type Fired(refusal) {
  /// The timer's key is not armed by this arming, or it is not due by the
  /// backend's clock: nothing ran.
  Moot
  /// Its command ran, with this answer.
  Ran(answer: Answer(refusal))
}

/// Fire `timer`, under `id`, in a turn of its partition: only if, read in
/// that turn under the partition's lock, its key is still armed by the
/// same arming and due by the backend's clock. Its command is the one
/// stored when it was armed.
pub fn fire(
  backend: Backend,
  rules: Rules(state, command, refusal),
  timer: TimerId,
  id: Id,
) -> Fired(refusal) {
  let now = backend.now()
  let ran =
    backend.turn(rules.name, timer.partition, fn(session) {
      let #(ending, fired) = case session.timer(timer.key) {
        Error(failure) -> #(Rollback, Ran(failed(failure)))
        Ok(Some(row)) if row.status == Armed && row.cause == timer.armed_by ->
          case timestamp.compare(row.due, now) {
            order.Gt -> #(Rollback, Moot)
            _ -> fire_armed(backend, rules, session, timer, id, row.body)
          }
        Ok(_) -> #(Rollback, Moot)
      }
      #(ending, to_dynamic(fired))
    })
  case ran {
    Ok(fired) -> from_dynamic(fired)
    Error(failure) -> Ran(failed(failure))
  }
}

fn fire_armed(
  backend: Backend,
  rules: Rules(state, command, refusal),
  session: Session,
  timer: TimerId,
  id: Id,
  body: String,
) -> #(Ending, Fired(refusal)) {
  case rescue(fn() { rules.commands.decode(body) }) {
    Error(reason) -> #(Rollback, Ran(NotWritten(Crashed(reason))))
    Ok(Error(error)) -> #(Rollback, Ran(undecodable(error)))
    Ok(Ok(command)) -> {
      let #(ending, answer) =
        in_turn(
          backend,
          rules,
          session,
          timer.partition,
          id,
          digest(body),
          command,
        )
      #(ending, Ran(answer))
    }
  }
}

/// Run `command`, under `id`, in a turn of its partition.
pub fn run(
  backend: Backend,
  rules: Rules(state, command, refusal),
  id: Id,
  command: command,
) -> Answer(refusal) {
  let addressed =
    rescue(fn() {
      #(rules.key(command), digest(rules.commands.encode(command)))
    })
  case addressed {
    Error(reason) -> NotWritten(Crashed(reason))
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
) -> #(Ending, Answer(refusal)) {
  case session.recorded(id) {
    Error(failure) -> #(Rollback, failed(failure))
    Ok(Some(record)) if record.digest != digest -> #(Rollback, Conflict)
    Ok(Some(Record(outcome: WasApplied, ..))) -> #(Rollback, Applied)
    Ok(Some(Record(outcome: WasRefused(text), ..))) ->
      case rescue(fn() { rules.refusals.decode(text) }) {
        Ok(Ok(refusal)) -> #(Rollback, Refused(refusal))
        Ok(Error(error)) -> #(Rollback, undecodable(error))
        Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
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
        Error(unwritten) -> #(Rollback, NotWritten(unwritten))
        Ok(Waits(reason)) -> #(Rollback, NotWritten(Deferred(reason)))
        Ok(Declined(refusal)) ->
          case rescue(fn() { rules.refusals.encode(refusal) }) {
            Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
            Ok(text) -> #(
              Commit(record: record(WasRefused(text)), lines: [], timers: []),
              Refused(refusal),
            )
          }
        Ok(Accepted(apply, effects)) ->
          case written(backend, rules, partition, id, effects) {
            Error(unwritten) -> #(Rollback, NotWritten(unwritten))
            Ok(#(lines, timers)) ->
              case rescue(fn() { apply(turn) }) {
                Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
                Ok(Error(storage.SaveFailed(_))) -> #(
                  Rollback,
                  NotWritten(Unavailable),
                )
                Ok(Ok(Nil)) -> #(
                  Commit(record: record(WasApplied), lines:, timers:),
                  Applied,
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
) -> Result(Decided(command, refusal), NotWritten) {
  use state <- result.try(load(rules, turn, For(command)))
  rescue(fn() { rules.decide(state, command) })
  |> result.map_error(Crashed)
}

fn load(
  rules: Rules(state, command, refusal),
  turn: Turn,
  need: Need(command),
) -> Result(state, NotWritten) {
  case rescue(fn() { rules.load(turn, need) }) {
    Ok(Ok(state)) -> Ok(state)
    Ok(Error(LoadFailed(_))) -> Error(Unavailable)
    Ok(Error(Unreadable(reason))) -> Error(Undecodable(reason))
    Error(reason) -> Error(Crashed(reason))
  }
}

/// The effects as outbox lines and timer changes, in order.
fn written(
  backend: Backend,
  rules: Rules(state, command, refusal),
  partition: Partition,
  id: Id,
  effects: List(Effect(command)),
) -> Result(#(List(Line), List(TimerChange)), NotWritten) {
  let now = backend.now()
  list.try_fold(effects, #([], []), fn(written, effect) {
    let #(lines, timers) = written
    let line = fn(message) {
      Ok(#([Line(cause: id, message:), ..lines], timers))
    }
    case effect {
      effect.Announce(of, _, _, _, _) if of != rules.name ->
        Error(Crashed(topic_of_another_context))
      effect.Announce(of, kind, version, about, body) ->
        line(backend.Fact(of:, kind:, version:, about:, body:))
      effect.Tell(to, version, partition, body) ->
        line(backend.Tell(to:, version:, partition:, body:))
      effect.Ask(to, version, partition, body) ->
        line(backend.Ask(to:, version:, partition:, body:))
      effect.Call(outside, body) -> line(backend.Call(outside:, body:))
      effect.Answer(_) -> Error(Crashed(answer_outside_an_ask))
      effect.Disarm(key) -> Ok(#(lines, [backend.Disarm(key:), ..timers]))
      effect.Arm(key, after, command) ->
        case
          rescue(fn() { #(rules.key(command), rules.commands.encode(command)) })
        {
          Error(reason) -> Error(Crashed(reason))
          Ok(#(its, _)) if its != partition ->
            Error(Crashed(timer_of_another_partition))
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

fn undecodable(error: DecodeError) -> Answer(refusal) {
  NotWritten(Undecodable(error.reason))
}

fn failed(failure: Failure) -> Answer(refusal) {
  case failure {
    backend.LockNotTaken -> NotWritten(canton.Busy)
    backend.StoreDown(_) -> NotWritten(Unavailable)
    backend.OutcomeUnknown(reason) -> Unknown(reason)
    backend.TurnCrashed(reason) -> NotWritten(Crashed(reason))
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
