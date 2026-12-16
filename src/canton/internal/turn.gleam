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
  type Backend, type Ending, type Failure, type Line, type Session, type Timer,
  type TimerChange, Commit, Line, Record, Rollback, WasApplied, WasRefused,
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
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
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

/// The inboxes of a system's contexts: the only ones a turn may tell or
/// ask.
pub type Directory =
  List(Name)

/// Why a tell or an ask addressed to an inbox the system does not have is a
/// defect of the sender's rules.
fn not_in_the_system(to: Name) -> String {
  "a tell or an ask addressed the inbox of "
  <> contract.name_text(to)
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
  /// An answer to something the partition `to` asked, or the result of
  /// something it called, which came of `root`: the command must be of
  /// that partition.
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

/// What a turn entered with a guard did.
pub type Run(answer, refusal) {
  /// What it was entered for is no longer offered (a delivery whose line
  /// is not its reader's head, a firing whose instance is not the armed
  /// one or not due): nothing ran.
  Moot
  /// Its command ran, with this answer. `passed`: its commit moved the
  /// delivering reader's place past the line.
  Ran(answer: Answer(answer, refusal), passed: Bool)
  /// No turn ran, and the answer came without one (a fact its listener
  /// ignores, a line that cannot become a command): whether what it was
  /// for is still offered was not read.
  Unturned(answer: Answer(answer, refusal))
}

/// Fire `timer`, under `id`, in a turn of its partition: only if, read
/// under the partition's lock, this instance is still the armed one, due by
/// the backend's clock and offered. Its command is the one its row keeps.
pub fn fire(
  backend: Backend,
  rules: Rules(state, command, answer, refusal),
  directory: Directory,
  timer: TimerId,
  id: Id,
) -> Run(answer, refusal) {
  let entry =
    backend.Entry(id:, guard: backend.Firing(timer:, now: backend.now()))
  let ran =
    backend.turn(rules.name, timer.partition, entry, fn(session) {
      let #(ending, answer) = case session.armed() {
        Error(failure) -> #(Rollback, failed(failure))
        Ok(rows) ->
          case list.partition(rows, fn(row) { row.command == timer.command }) {
            #([row], others) if row.generation == timer.generation ->
              // The instance is spent first: the others are what stays
              // armed for the command's own turn.
              fire_armed(
                backend,
                rules,
                directory,
                session,
                timer,
                id,
                row,
                others,
              )
            // The guard read it armed under the lock: not reached.
            _ -> #(Rollback, NotWritten(Crashed("the timer moved in its turn")))
          }
      }
      #(ending, to_dynamic(answer))
    })
  case ran {
    Ok(answer) -> Ran(from_dynamic(answer), passed: False)
    Error(backend.NotOffered) -> Moot
    Error(failure) -> Ran(failed(failure), passed: False)
  }
}

fn fire_armed(
  backend: Backend,
  rules: Rules(state, command, answer, refusal),
  directory: Directory,
  session: Session,
  timer: TimerId,
  id: Id,
  row: Timer,
  others: List(Timer),
) -> #(Ending, Answer(answer, refusal)) {
  case rescue(fn() { rules.commands.decode(row.command) }) {
    Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
    Ok(Error(error)) -> #(Rollback, undecodable(error))
    Ok(Ok(command)) -> {
      let #(ending, answer) =
        in_turn(
          backend,
          rules,
          directory,
          session,
          timer.partition,
          id,
          row.command,
          command,
          None,
          backend.Derived(row.root),
          fn() { Ok(others) },
        )
      // A firing that commits spends its instance in the same commit,
      // first, so that the command it arms again is a new instance.
      let ending = case ending {
        Commit(record:, lines:, timers:) ->
          Commit(record:, lines:, timers: [
            backend.Spend(command: timer.command, generation: timer.generation),
            ..timers
          ])
        other -> other
      }
      #(ending, answer)
    }
  }
}

/// Store what came of the call written as the line `call`, under `id`, in
/// a turn of the partition that called: the result as the call's answer,
/// a line of that partition, with the record of `id` and the calling
/// context's place moved past the call, in one commit; only while the call
/// is still its reader's head and offered. No command runs: the answer
/// line is delivered as an ask's answer is.
pub fn store(
  backend: Backend,
  call: LineId,
  id: Id,
  input: String,
  root: Root,
  came: contract.Reply(String, String),
) -> Run(Nil, refusal) {
  let entry =
    backend.Entry(
      id:,
      guard: backend.Delivering(line: call, now: backend.now()),
    )
  let ran =
    backend.turn(call.of, call.partition, entry, fn(_session) {
      #(
        Commit(
          record: Record(
            id:,
            command: input,
            outcome: WasApplied(""),
            source: backend.Derived(root),
          ),
          lines: [Line(cause: id, message: backend.Answer(ask: call, came:))],
          timers: [],
        ),
        to_dynamic(Nil),
      )
    })
  case ran {
    Ok(_) -> Ran(Applied(Nil), passed: True)
    Error(backend.NotOffered) -> Moot
    Error(failure) -> Ran(failed(failure), passed: False)
  }
}

/// Run `command`, under `id`, in a turn of its partition, as it arrived,
/// if `guard` holds under the partition's lock.
pub fn run(
  backend: Backend,
  rules: Rules(state, command, answer, refusal),
  directory: Directory,
  id: Id,
  command: command,
  arrival: Arrival,
  guard: backend.Guard,
) -> Run(answer, refusal) {
  let addressed =
    rescue(fn() { #(rules.key(command), rules.commands.encode(command)) })
  let delivering = case guard {
    backend.Delivering(..) -> True
    _ -> False
  }
  case addressed, arrival {
    Error(reason), _ -> Unturned(NotWritten(Crashed(reason)))
    Ok(#(partition, _)), Back(to:, ..) if partition != to ->
      Unturned(NotWritten(Crashed(back_to_another_partition)))
    Ok(#(partition, body)), _ -> {
      let owed = case arrival {
        Asked(ask:, ..) -> Some(ask)
        Direct(..) | Delivered(..) | Back(..) -> None
      }
      let ran =
        backend.turn(
          rules.name,
          partition,
          backend.Entry(id:, guard:),
          fn(session) {
            let #(ending, outcome) =
              in_turn(
                backend,
                rules,
                directory,
                session,
                partition,
                id,
                body,
                command,
                owed,
                source(arrival),
                session.armed,
              )
            let passed = case ending {
              Commit(..) | backend.Seen -> delivering
              Rollback -> False
            }
            #(ending, to_dynamic(Ran(outcome, passed:)))
          },
        )
      case ran {
        Ok(outcome) -> from_dynamic(outcome)
        Error(backend.NotOffered) -> Moot
        Error(failure) -> Ran(failed(failure), passed: False)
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
  body: String,
  command: command,
  owed: Option(LineId),
  source: backend.Source,
  armed: fn() -> Result(List(Timer), Failure),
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
    // The id was used before: for the same command if the one recorded,
    // read with today's codec, is equal to it, whatever text wrote it.
    Ok(Some(record)) ->
      case rescue(fn() { rules.commands.decode(record.command) }) {
        Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
        Ok(Error(error)) -> #(Rollback, undecodable(error))
        Ok(Ok(recorded)) if recorded != command -> #(Rollback, Conflict)
        Ok(Ok(_)) -> answered_before(rules, record.outcome)
      }
    Ok(None) -> {
      let turn =
        storage.open(
          context: rules.name,
          partition:,
          native: session.native,
          writable: True,
        )
      let record = fn(outcome) { Record(id:, command: body, outcome:, source:) }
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
            armed_commands(rules, effects, armed),
            rescue(fn() {
              let answer = answer()
              #(answer, rules.answers.encode(answer))
            })
          {
            Error(answer), _ -> #(Rollback, answer)
            _, Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
            Ok(armed), Ok(#(answer, text)) ->
              case
                written(
                  backend,
                  rules,
                  directory,
                  partition,
                  id,
                  effects,
                  armed,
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

/// The answer recorded for a command sent again, read with today's codecs.
fn answered_before(
  rules: Rules(state, command, answer, refusal),
  outcome: backend.Outcome,
) -> #(Ending, Answer(answer, refusal)) {
  case outcome {
    WasApplied(text) ->
      case rescue(fn() { rules.answers.decode(text) }) {
        Ok(Ok(answer)) -> #(backend.Seen, Applied(answer))
        Ok(Error(error)) -> #(Rollback, undecodable(error))
        Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
      }
    WasRefused(text) ->
      case rescue(fn() { rules.refusals.decode(text) }) {
        Ok(Ok(refusal)) -> #(backend.Seen, Refused(refusal))
        Ok(Error(error)) -> #(Rollback, undecodable(error))
        Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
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
  armed: List(#(String, command)),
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
    armed,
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
  armed: List(#(String, command)),
) -> Result(#(List(Line), List(TimerChange)), NotWritten) {
  let now = backend.now()
  list.try_fold(effects, #([], []), fn(written, effect) {
    let #(lines, timers) = written
    let line = fn(message) {
      Ok(#([Line(cause: id, message:), ..lines], timers))
    }
    case effect {
      effect.Announce(of, _, _) if of != rules.name ->
        Error(Crashed(topic_of_another_context))
      effect.Announce(of, kind, body) -> line(backend.Fact(of:, kind:, body:))
      effect.Tell(to, partition, body) ->
        case list.contains(directory, to) {
          False -> Error(Crashed(not_in_the_system(to)))
          True -> line(backend.Tell(to:, partition:, body:))
        }
      effect.Ask(to, partition, body) ->
        case list.contains(rules.asks, to), list.contains(directory, to) {
          False, _ -> Error(Crashed(ask_without_hearing))
          True, False -> Error(Crashed(not_in_the_system(to)))
          True, True -> line(backend.Ask(to:, partition:, body:))
        }
      effect.Call(outside, body) ->
        case list.contains(rules.calls, outside) {
          False -> Error(Crashed(call_without_hearing))
          True -> line(backend.Call(outside:, body:))
        }
      // The timer of a command is every armed row whose command reads as
      // an equal value: the rows an earlier format wrote are disarmed, and
      // the command is armed or disarmed as written today.
      effect.Disarm(command) -> {
        use #(key, others) <- result.map(timer_keys(
          rules,
          partition,
          armed,
          command,
        ))
        #(lines, [backend.Disarm(key), ..disarmed(others, timers)])
      }
      effect.Arm(after, command) -> {
        use #(key, others) <- result.map(timer_keys(
          rules,
          partition,
          armed,
          command,
        ))
        let arm = backend.Arm(command: key, due: timestamp.add(now, after))
        #(lines, [arm, ..disarmed(others, timers)])
      }
    }
  })
  |> result.map(fn(written) {
    #(list.reverse(written.0), list.reverse(written.1))
  })
}

/// The disarming of each of `keys`, put before `timers`, which are in
/// reverse order.
fn disarmed(
  keys: List(String),
  timers: List(TimerChange),
) -> List(TimerChange) {
  list.fold(keys, timers, fn(timers, key) { [backend.Disarm(key), ..timers] })
}

/// A timer's command as its inbox's codec writes it today, the key of its
/// row; and the keys of the other armed rows whose command is an equal
/// value, written in an earlier format. It must belong to the turn's
/// partition.
fn timer_keys(
  rules: Rules(state, command, answer, refusal),
  partition: Partition,
  armed: List(#(String, command)),
  command: command,
) -> Result(#(String, List(String)), NotWritten) {
  case rescue(fn() { #(rules.key(command), rules.commands.encode(command)) }) {
    Error(reason) -> Error(Crashed(reason))
    Ok(#(its, _)) if its != partition ->
      Error(Crashed(timer_of_another_partition))
    Ok(#(_, key)) ->
      Ok(#(
        key,
        list.filter_map(armed, fn(row) {
          case row.1 == command && row.0 != key {
            True -> Ok(row.0)
            False -> Error(Nil)
          }
        }),
      ))
  }
}

/// The partition's armed timers, by key, each with its command read with
/// today's codec: read only when the effects arm or disarm a timer. A row
/// the codec cannot read may be the timer of a command the effects name,
/// so the turn writes nothing.
fn armed_commands(
  rules: Rules(state, command, answer, refusal),
  effects: List(Effect(command)),
  armed: fn() -> Result(List(Timer), Failure),
) -> Result(List(#(String, command)), Answer(answer, refusal)) {
  let timed =
    list.any(effects, fn(effect) {
      case effect {
        effect.Arm(..) | effect.Disarm(..) -> True
        _ -> False
      }
    })
  use <- bool.guard(!timed, Ok([]))
  case armed() {
    Error(failure) -> Error(failed(failure))
    Ok(rows) ->
      list.try_map(rows, fn(row) {
        case rescue(fn() { rules.commands.decode(row.command) }) {
          Ok(Ok(command)) -> Ok(#(row.command, command))
          Ok(Error(error)) -> Error(undecodable(error))
          Error(reason) -> Error(NotWritten(Crashed(reason)))
        }
      })
  }
}

/// A query: the partition's state as committed, outside any turn.
pub fn read(
  backend: Backend,
  rules: Rules(state, command, answer, refusal),
  partition: Partition,
) -> Result(state, LoadError) {
  let read =
    backend.query(rules.name, partition, fn(native) {
      let turn =
        storage.open(context: rules.name, partition:, native:, writable: False)
      to_dynamic(case rescue(fn() { rules.load(turn, Whole) }) {
        Ok(loaded) -> loaded
        Error(reason) -> Error(LoadFailed("the load crashed: " <> reason))
      })
    })
  case read {
    Ok(loaded) -> from_dynamic(loaded)
    Error(failure) -> Error(LoadFailed(unread(failure)))
  }
}

/// Why a query got no handle from its backend.
fn unread(failure: Failure) -> String {
  case failure {
    backend.StoreDown(reason) | backend.TurnCrashed(reason) -> reason
    backend.OutcomeUnknown(canton.CommitUnanswered(reason)) -> reason
    backend.LockNotTaken -> "the lock was not taken"
    backend.NotOffered -> "the work is no longer offered"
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
    // Only a guarded turn is not offered, and its caller reads that first.
    backend.NotOffered -> NotWritten(canton.Busy)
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
