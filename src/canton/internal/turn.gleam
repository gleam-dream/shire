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
import canton/contract.{type DecodeError, type Id, type Name, type Partition}
import canton/internal/effect.{type Effect}
import canton/internal/rules.{
  type Decided, type Rules, Accepted, Deferred as Waits, Refused as Declined,
}
import canton/storage.{
  type LoadError, type Need, type Turn, For, LoadFailed, Unreadable, Whole,
}
import canton/work.{type LineId, type Root, type TimerId}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/time/timestamp

/// Why the rules ask for something a turn cannot do. Each is a defect of
/// the rules, and the same command does it again.
const timer_of_another_partition =
  "a timer was armed or disarmed with a command of another partition"

const topic_of_another_context =
  "a fact was announced on a topic another context owns"

const ask_without_hearing =
  "an inbox was asked whose answers the context declared no hearing for"

const call_without_hearing =
  "an outside was called whose results the context declared no hearing for"

const back_to_another_partition =
  "an answer or a result became a command of another partition than the one that asked or called"

/// The inboxes of a system's contexts, each at its version: the only ones
/// a turn may tell or ask.
pub type Directory =
  List(#(Name, Int))

/// Why a tell or an ask addressed to an inbox the system does not have is a
/// defect of the sender's rules.
fn not_in_the_system(to: Name, version: Int) -> String {
  "a tell or an ask addressed the inbox of "
  <> contract.name_text(to)
  <> " at version "
  <> int.to_string(version)
  <> ", which the system does not have"
}

/// How a command came to its turn, which says where it came from, whether
/// an answer is owed and to which partition the command must belong.
pub type Arrival {
  /// From a caller, sent with `origin` as the plan's codec wrote it: the
  /// command is its own root.
  Direct(origin: String)
  /// From a fact or a tell that came of the direct command at `root`: no
  /// answer is owed.
  Delivered(root: Root)
  /// From the ask written as the line `ask`, which came of `root`: an
  /// answer is owed to it.
  Asked(ask: LineId, root: Root)
  /// An answer to, or the result of, something the partition `to` asked
  /// or called, which came of `root`: the command must be of that
  /// partition.
  Back(to: Partition, root: Root)
}

/// Where a command that arrived so came from, as its record says.
fn source(arrival: Arrival) -> backend.Source {
  case arrival {
    Direct(origin) -> backend.Direct(origin)
    Delivered(root) | Asked(root:, ..) | Back(root:, ..) ->
      backend.Derived(root)
  }
}

/// What firing a timer did.
pub type Fired(answer, refusal) {
  /// This instance of the timer is not the armed one, or it is not due by
  /// the backend's clock: nothing ran.
  Moot
  /// Its command ran, with this answer.
  Ran(answer: Answer(answer, refusal))
}

/// Fire `timer`, under `id`, in a turn of its partition: only if, read in
/// that turn under the partition's lock, this instance is still the armed
/// one and due by the backend's clock. Its command is the one it is named
/// by.
pub fn fire(
  backend: Backend,
  rules: Rules(state, command, answer, refusal),
  directory: Directory,
  timer: TimerId,
  id: Id,
) -> Fired(answer, refusal) {
  let now = backend.now()
  let ran =
    backend.turn(rules.name, timer.partition, fn(session) {
      let #(ending, fired) = case session.timer(timer.command) {
        Error(failure) -> #(Rollback, Ran(failed(failure)))
        Ok(Some(row))
          if row.status == Armed && row.generation == timer.generation
        ->
          case timestamp.compare(row.due, now) {
            order.Gt -> #(Rollback, Moot)
            _ ->
              fire_armed(
                backend,
                rules,
                directory,
                session,
                timer,
                id,
                row.command,
                row.root,
              )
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
  rules: Rules(state, command, answer, refusal),
  directory: Directory,
  session: Session,
  timer: TimerId,
  id: Id,
  body: String,
  root: Root,
) -> #(Ending, Fired(answer, refusal)) {
  case rescue(fn() { rules.commands.decode(body) }) {
    Error(reason) -> #(Rollback, Ran(NotWritten(Crashed(reason))))
    Ok(Error(error)) -> #(Rollback, Ran(undecodable(error)))
    Ok(Ok(command)) -> {
      let #(ending, answer) =
        in_turn(
          backend,
          rules,
          directory,
          session,
          timer.partition,
          id,
          digest(body),
          command,
          None,
          backend.Derived(root),
        )
      // A firing that commits spends its instance in the same commit,
      // first, so that the command it arms again is a new instance.
      let ending = case ending {
        Commit(record:, lines:, timers:) ->
          Commit(record:, lines:, timers: [
            backend.Spend(command: timer.command, generation: timer.generation),
            ..timers
          ])
        Rollback -> Rollback
      }
      #(ending, Ran(answer))
    }
  }
}

/// Run `command`, under `id`, in a turn of its partition, as it arrived.
pub fn run(
  backend: Backend,
  rules: Rules(state, command, answer, refusal),
  directory: Directory,
  id: Id,
  command: command,
  arrival: Arrival,
) -> Answer(answer, refusal) {
  let addressed =
    rescue(fn() {
      #(rules.key(command), digest(rules.commands.encode(command)))
    })
  case addressed, arrival {
    Error(reason), _ -> NotWritten(Crashed(reason))
    Ok(#(partition, _)), Back(to:, ..) if partition != to ->
      NotWritten(Crashed(back_to_another_partition))
    Ok(#(partition, digest)), _ -> {
      let owed = case arrival {
        Asked(ask:, ..) -> Some(ask)
        Direct(..) | Delivered(..) | Back(..) -> None
      }
      let ran =
        backend.turn(rules.name, partition, fn(session) {
          let #(ending, outcome) =
            in_turn(
              backend,
              rules,
              directory,
              session,
              partition,
              id,
              digest,
              command,
              owed,
              source(arrival),
            )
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
  rules: Rules(state, command, answer, refusal),
  directory: Directory,
  session: Session,
  partition: Partition,
  id: Id,
  digest: String,
  command: command,
  owed: Option(LineId),
  source: backend.Source,
) -> #(Ending, Answer(answer, refusal)) {
  // The answer owed to an ask, if any, as a line of this turn.
  let answering = fn(came) {
    case owed {
      None -> []
      Some(ask) -> [Line(cause: id, message: backend.Answer(ask:, came:))]
    }
  }
  case session.recorded(id) {
    Error(failure) -> #(Rollback, failed(failure))
    Ok(Some(record)) if record.digest != digest -> #(Rollback, Conflict)
    Ok(Some(Record(outcome: WasApplied(text), ..))) ->
      case rescue(fn() { rules.answers.decode(text) }) {
        Ok(Ok(answer)) -> #(Rollback, Applied(answer))
        Ok(Error(error)) -> #(Rollback, undecodable(error))
        Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
      }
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
      let record = fn(outcome) { Record(id:, digest:, outcome:, source:) }
      case decide(rules, turn, command) {
        Error(unwritten) -> #(Rollback, NotWritten(unwritten))
        Ok(Waits(reason)) -> #(Rollback, NotWritten(Deferred(reason)))
        // A refusal owed to someone, the sender or an asker, is recorded
        // and sent; one nobody is owed writes nothing, so it is decided
        // again against the state of its next try.
        Ok(Declined(refusal)) ->
          case source, owed {
            backend.Derived(_), None -> #(Rollback, Refused(refusal))
            _, _ ->
              case rescue(fn() { rules.refusals.encode(refusal) }) {
                Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
                Ok(text) -> #(
                  Commit(
                    record: record(WasRefused(text)),
                    lines: answering(contract.Refused(text)),
                    timers: [],
                  ),
                  Refused(refusal),
                )
              }
          }
        Ok(Accepted(apply:, effects:, answer:)) ->
          case
            rescue(fn() {
              let answer = answer()
              #(answer, rules.answers.encode(answer))
            })
          {
            Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
            Ok(#(answer, text)) ->
              case
                written(
                  backend,
                  rules,
                  directory,
                  partition,
                  id,
                  effects,
                  owed,
                  text,
                )
              {
                Error(unwritten) -> #(Rollback, NotWritten(unwritten))
                Ok(#(lines, timers)) ->
                  case rescue(fn() { apply(turn) }) {
                    Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
                    Ok(Error(storage.SaveFailed(_))) -> #(
                      Rollback,
                      NotWritten(Unavailable),
                    )
                    Ok(Ok(Nil)) -> #(
                      Commit(record: record(WasApplied(text)), lines:, timers:),
                      Applied(answer),
                    )
                  }
              }
          }
      }
    }
  }
}

fn decide(
  rules: Rules(state, command, answer, refusal),
  turn: Turn,
  command: command,
) -> Result(Decided(command, answer, refusal), NotWritten) {
  use state <- result.try(load(rules, turn, For(command)))
  rescue(fn() { rules.decide(state, command) })
  |> result.map_error(Crashed)
}

fn load(
  rules: Rules(state, command, answer, refusal),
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

/// The effects as outbox lines and timer changes, in order, and after them
/// the answer, if one is owed.
fn written(
  backend: Backend,
  rules: Rules(state, command, answer, refusal),
  directory: Directory,
  partition: Partition,
  id: Id,
  effects: List(Effect(command)),
  owed: Option(LineId),
  answer: String,
) -> Result(#(List(Line), List(TimerChange)), NotWritten) {
  use #(lines, timers) <- result.try(effects_written(
    backend,
    rules,
    directory,
    partition,
    id,
    effects,
  ))
  case owed {
    None -> Ok(#(lines, timers))
    Some(ask) -> {
      let line =
        Line(
          cause: id,
          message: backend.Answer(ask:, came: contract.Answered(answer)),
        )
      Ok(#(list.append(lines, [line]), timers))
    }
  }
}

fn effects_written(
  backend: Backend,
  rules: Rules(state, command, answer, refusal),
  directory: Directory,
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
        case list.contains(directory, #(to, version)) {
          False -> Error(Crashed(not_in_the_system(to, version)))
          True -> line(backend.Tell(to:, version:, partition:, body:))
        }
      effect.Ask(to, version, partition, body) ->
        case
          list.contains(rules.asks, #(to, version)),
          list.contains(directory, #(to, version))
        {
          False, _ -> Error(Crashed(ask_without_hearing))
          True, False -> Error(Crashed(not_in_the_system(to, version)))
          True, True -> line(backend.Ask(to:, version:, partition:, body:))
        }
      effect.Call(outside, body) ->
        case list.contains(rules.calls, outside) {
          False -> Error(Crashed(call_without_hearing))
          True -> line(backend.Call(outside:, body:))
        }
      effect.Disarm(command) -> {
        use command <- result.map(timer_command(rules, partition, command))
        #(lines, [backend.Disarm(command:), ..timers])
      }
      effect.Arm(after, command) -> {
        use command <- result.map(timer_command(rules, partition, command))
        let arm = backend.Arm(command:, due: timestamp.add(now, after))
        #(lines, [arm, ..timers])
      }
    }
  })
  |> result.map(fn(written) {
    #(list.reverse(written.0), list.reverse(written.1))
  })
}

/// A timer's command, as its inbox's codec writes it: the timer's name. It
/// must belong to the turn's partition.
fn timer_command(
  rules: Rules(state, command, answer, refusal),
  partition: Partition,
  command: command,
) -> Result(String, NotWritten) {
  case rescue(fn() { #(rules.key(command), rules.commands.encode(command)) }) {
    Error(reason) -> Error(Crashed(reason))
    Ok(#(its, _)) if its != partition ->
      Error(Crashed(timer_of_another_partition))
    Ok(#(_, written)) -> Ok(written)
  }
}

/// A query: the partition's state as committed, outside any turn.
pub fn read(
  backend: Backend,
  rules: Rules(state, command, answer, refusal),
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

fn undecodable(error: DecodeError) -> Answer(answer, refusal) {
  NotWritten(Undecodable(error.reason))
}

fn failed(failure: Failure) -> Answer(answer, refusal) {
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
