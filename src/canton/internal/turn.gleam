//// One command's turn, written once above the backend port: in its
//// partition's turn, look up the id; if it was decided before, answer as
//// then; otherwise load, decide, evolve, save, write the effects and the
//// record, and commit. Anything that fails or crashes before the commit
//// writes nothing.

import canton.{
  type Answer, type NotWritten, Applied, Conflict, Crashed, NotWritten, Owed,
  Refused, Unavailable, Undecodable, Unknown,
}
import canton/backend.{
  type Backend, type Ending, type Failure, type Line, type Owing, type Session,
  type Settled, type Timer, type TimerChange, type TurnFailure, Commit, Line,
  Record, Rollback, WasApplied, WasOwed, WasRefused,
}
import canton/contract.{type DecodeError, type Id, type Name, type Partition}
import canton/internal/effect.{type Effect}
import canton/internal/rules.{
  type Rules, type Settling, Accepted, Owing as Owes, Reacted,
  Refused as Declined, SetAside,
}
import canton/storage.{
  type LoadError, type Need, type Turn, For, LoadFailed, Unreadable, Whole,
}
import canton/work.{type LineId, type Root, type TimerId}
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/time/timestamp.{type Timestamp}

/// Why the rules ask for something a turn cannot do. Each is a defect of
/// the rules, and the same input does it again.
const topic_of_another_context =
  "a fact was announced on a topic another context owns"

const ask_without_hearing =
  "an inbox was asked whose answers the context declared no hearing for"

const call_without_hearing =
  "an outside was called whose results the context declared no hearing for"

const settle_of_another_context =
  "an answer owed was settled through another context's inbox"

const settle_of_another_partition =
  "an answer owed was settled for a command of another partition"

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

/// How a command came to its turn, which says where it came from and
/// whether an answer is owed.
pub type Arrival {
  /// From a caller, sent with `origin` as the plan's codec wrote it: the
  /// command is its own root.
  Direct(origin: String)
  /// From a tell at `depth` that came of the direct command at `root`: no
  /// answer is owed.
  Delivered(root: Root, depth: Int)
  /// From the ask written as the line `ask`, at `depth`, which came of
  /// `root`: an answer is owed to it.
  Asked(ask: LineId, root: Root, depth: Int)
}

/// The depth of a command that arrived so: a direct command begins its
/// chain.
fn depth_of(arrival: Arrival) -> Int {
  case arrival {
    Direct(..) -> 0
    Delivered(depth:, ..) | Asked(depth:, ..) -> depth
  }
}

/// Where a command that arrived so came from, as its record says.
fn source(arrival: Arrival) -> backend.Source {
  case arrival {
    Direct(origin) -> backend.Direct(origin)
    Delivered(root:, ..) | Asked(root:, ..) -> backend.Derived(root)
  }
}

/// What a turn entered with a guard did.
pub type Run(answer, refusal) {
  /// What it was entered for is no longer offered (a delivery whose line
  /// is not its reader's head, a firing whose instance is not the armed
  /// one or not due): nothing ran.
  Moot
  /// Its input ran, with this answer. `passed`: its commit moved the
  /// delivering reader's place past the line.
  Ran(answer: Answer(answer, refusal), passed: Bool)
  /// No turn ran, and the answer came without one (a fact its listener
  /// ignores, a line that cannot become an input): whether what it was
  /// for is still offered was not read.
  Unturned(answer: Answer(answer, refusal))
}

/// The time of a turn: the instant its guard is checked at, or, for a
/// command sent directly or a call's result stored, the backend's clock
/// read once.
fn time_of(backend: Backend, guard: backend.Guard) -> Timestamp {
  case guard {
    backend.Delivering(now:, ..) | backend.Firing(now:, ..) -> now
    backend.Unguarded | backend.Storing(_) -> backend.now()
  }
}

/// A turn of `partition`, entered with `guard`, at the time of the guard:
/// `work` gives its ending, the depth of the input it handled, and what it
/// carries out, which comes back with whether its commit passed the
/// delivering reader's place. Its lines and armings are written at their
/// depths from the input's (`deepened`).
fn turned(
  backend: Backend,
  context: Name,
  partition: Partition,
  id: Id,
  guard: backend.Guard,
  work: fn(Session, Timestamp) -> #(Ending, Int, a),
) -> Result(#(a, Bool), TurnFailure) {
  let now = time_of(backend, guard)
  let delivering = case guard {
    backend.Delivering(passes:, ..) -> passes
    _ -> False
  }
  backend.turn(context, partition, backend.Entry(id:, guard:), fn(session) {
    let #(ending, depth, carried) = work(session, now)
    let passed = case ending {
      Commit(..) | backend.Seen -> delivering
      Rollback -> False
    }
    #(deepened(ending, depth, now), to_dynamic(#(carried, passed)))
  })
  |> result.map(from_dynamic)
}

/// What a guarded turn that answers came to.
fn ran(turned: Result(#(Answer(a, r), Bool), TurnFailure)) -> Run(a, r) {
  case turned {
    Ok(#(answer, passed)) -> Ran(answer, passed:)
    Error(backend.NotOffered) -> Moot
    Error(failure) -> Ran(failed(failure), passed: False)
  }
}

/// Fire `timer`, under `id`, in a turn of its partition: only if, read
/// under the partition's lock, this instance is still the armed one, due by
/// the backend's clock and offered. Its signal is the one its row keeps.
/// `Error(depth)`: its row's depth is past `deepest`, and nothing ran.
pub fn fire(
  backend: Backend,
  rules: Rules(state, command, signal, answer, refusal),
  directory: Directory,
  timer: TimerId,
  id: Id,
  deepest: Int,
) -> Result(Run(Nil, String), Int) {
  let guard = backend.Firing(timer:, now: backend.now())
  let turned =
    turned(backend, rules.name, timer.partition, id, guard, fn(session, now) {
      case session.armed() {
        Error(failure) -> #(Rollback, 0, Ok(unavailable(failure)))
        Ok(rows) ->
          case list.partition(rows, fn(row) { row.signal == timer.signal }) {
            #([row], _) if row.depth > deepest -> #(
              Rollback,
              0,
              Error(row.depth),
            )
            // The instance is spent first: the others are what stays
            // armed for the signal's own turn.
            #([row], others) -> {
              let #(ending, answer) =
                fire_armed(
                  rules,
                  directory,
                  session,
                  timer,
                  id,
                  row,
                  others,
                  now,
                )
              #(ending, row.depth, Ok(answer))
            }
            // The guard read it armed under the lock.
            _ -> #(Rollback, 0, Ok(NotWritten(Crashed(timer_moved))))
          }
      }
    })
  case turned {
    Ok(#(Error(depth), _)) -> Error(depth)
    Ok(#(Ok(answer), passed)) -> Ok(Ran(answer, passed:))
    Error(failure) -> Ok(ran(Error(failure)))
  }
}

const timer_moved = "the timer moved in its turn"

/// A commit's lines and armings at their depths: a line one turn down from
/// the turn's input at `depth`; a timer as well when it is due at or before
/// the turn's time `now`, and at depth zero when it waits for the clock,
/// which begins a new chain.
fn deepened(ending: Ending, depth: Int, now: Timestamp) -> Ending {
  case ending {
    Commit(record:, lines:, timers:, owes:, settled:) ->
      Commit(
        record:,
        owes:,
        settled:,
        lines: list.map(lines, fn(line) { Line(..line, depth: depth + 1) }),
        timers: list.map(timers, fn(change) {
          case change {
            backend.Arm(signal:, due:, ..) ->
              backend.Arm(
                signal:,
                due:,
                depth: case timestamp.compare(due, now) {
                  order.Gt -> 0
                  _ -> depth + 1
                },
              )
            other -> other
          }
        }),
      )
    other -> other
  }
}

fn fire_armed(
  rules: Rules(state, command, signal, answer, refusal),
  directory: Directory,
  session: Session,
  timer: TimerId,
  id: Id,
  row: Timer,
  others: List(Timer),
  now: Timestamp,
) -> #(Ending, Answer(Nil, String)) {
  case rescue(fn() { rules.signals.decode(row.signal) }) {
    Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
    Ok(Error(error)) -> #(Rollback, undecodable(error))
    Ok(Ok(signal)) -> {
      let #(ending, answer) =
        reacted(
          rules,
          directory,
          session,
          timer.partition,
          id,
          signal,
          row.root,
          now,
          fn() { Ok(others) },
        )
      // A firing that commits spends its instance in the same commit,
      // first, so that the signal it arms again is a new instance.
      let ending = case ending {
        Commit(timers:, ..) ->
          Commit(..ending, timers: [
            backend.Spend(signal: timer.signal, generation: timer.generation),
            ..timers
          ])
        other -> other
      }
      #(ending, answer)
    }
  }
}

/// What storing a call's result did.
pub type Storing {
  /// Stored now, as the call's answer.
  Stored
  /// The call is done: a result was stored before, or a person passed it
  /// over. Nothing was written.
  AlreadyDone
  /// Certain: nothing was stored.
  NotStored(why: NotWritten)
  /// Not known whether it was stored.
  StoreUnsure(why: canton.Unknown)
}

/// Store what came of the call written as the line `call`, at `depth`,
/// under `id`, in a turn of the partition that called: the result as the
/// call's answer, a line of that partition one deeper than the call, with
/// the record of `id`, in one commit that makes the call done; only while
/// the call is not done. No rule runs: the answer line is delivered as an
/// ask's answer is.
pub fn store(
  backend: Backend,
  call: LineId,
  id: Id,
  input: String,
  root: Root,
  depth: Int,
  came: contract.Reply(String, String),
) -> Storing {
  let turned =
    turned(
      backend,
      call.of,
      call.partition,
      id,
      backend.Storing(call),
      fn(_session, now) {
        #(
          Commit(
            record: Record(
              id:,
              command: input,
              outcome: WasApplied(""),
              source: backend.Derived(root),
              at: now,
            ),
            lines: [
              Line(
                cause: id,
                message: backend.Answer(ask: call, came:),
                depth: 0,
              ),
            ],
            timers: [],
            owes: None,
            settled: [],
          ),
          depth,
          Nil,
        )
      },
    )
  case turned {
    Ok(_) -> Stored
    Error(backend.NotOffered) -> AlreadyDone
    Error(backend.OutcomeUnknown(why)) -> StoreUnsure(why)
    Error(backend.LockNotTaken) -> NotStored(canton.Busy)
    Error(backend.Unanswered(_)) -> NotStored(Unavailable)
    Error(backend.TurnCrashed(reason)) -> NotStored(Crashed(reason))
  }
}

/// Send `command` directly, under `id`, with its origin as the plan's codec
/// wrote it, in a turn of its partition: a direct command is its own root,
/// and begins its chain.
pub fn send(
  backend: Backend,
  rules: Rules(state, command, signal, answer, refusal),
  directory: Directory,
  id: Id,
  command: command,
  origin: String,
) -> Answer(answer, refusal) {
  case
    command_turn(
      backend,
      rules,
      directory,
      id,
      command,
      Direct(origin),
      backend.Unguarded,
    )
  {
    Error(answer) -> answer
    Ok(Ok(#(answer, _))) -> answer
    Ok(Error(failure)) -> failed(failure)
  }
}

/// Run `command`, delivered under `id`, in a turn of its partition, as it
/// arrived, if `guard` holds under the partition's lock.
pub fn run(
  backend: Backend,
  rules: Rules(state, command, signal, answer, refusal),
  directory: Directory,
  id: Id,
  command: command,
  arrival: Arrival,
  guard: backend.Guard,
) -> Run(answer, refusal) {
  case command_turn(backend, rules, directory, id, command, arrival, guard) {
    Error(answer) -> Unturned(answer)
    Ok(turned) -> ran(turned)
  }
}

/// A command's turn, or, if its key or its codec crashes, the answer of no
/// turn.
fn command_turn(
  backend: Backend,
  rules: Rules(state, command, signal, answer, refusal),
  directory: Directory,
  id: Id,
  command: command,
  arrival: Arrival,
  guard: backend.Guard,
) -> Result(
  Result(#(Answer(answer, refusal), Bool), TurnFailure),
  Answer(answer, refusal),
) {
  case rescue(fn() { #(rules.key(command), rules.commands.encode(command)) }) {
    Error(reason) -> Error(NotWritten(Crashed(reason)))
    Ok(#(partition, body)) ->
      Ok(
        turned(backend, rules.name, partition, id, guard, fn(session, now) {
          let #(ending, answer) =
            decided(
              rules,
              directory,
              session,
              partition,
              id,
              body,
              command,
              arrival,
              now,
            )
          #(ending, depth_of(arrival), answer)
        }),
      )
  }
}

/// Run `signal`, under `id`, in a turn of `partition`, as having come of
/// `root` at `depth`, if `guard` holds under the partition's lock. Its
/// answer's refusal is the reason it was set aside, if it was.
pub fn react(
  backend: Backend,
  rules: Rules(state, command, signal, answer, refusal),
  directory: Directory,
  id: Id,
  signal: signal,
  partition: Partition,
  root: Root,
  depth: Int,
  guard: backend.Guard,
) -> Run(Nil, String) {
  turned(backend, rules.name, partition, id, guard, fn(session, now) {
    let #(ending, answer) =
      reacted(
        rules,
        directory,
        session,
        partition,
        id,
        signal,
        root,
        now,
        session.armed,
      )
    #(ending, depth, answer)
  })
  |> ran
}

/// A command's turn: answered from its record if its id was recorded
/// before, otherwise decided at `now`.
fn decided(
  rules: Rules(state, command, signal, answer, refusal),
  directory: Directory,
  session: Session,
  partition: Partition,
  id: Id,
  body: String,
  command: command,
  arrival: Arrival,
  now: Timestamp,
) -> #(Ending, Answer(answer, refusal)) {
  let source = source(arrival)
  // The answer owed to an ask, if any, as a line of this turn.
  let answering = fn(came) {
    case arrival {
      Asked(ask:, ..) -> [
        Line(cause: id, message: backend.Answer(ask:, came:), depth: 0),
      ]
      Direct(..) | Delivered(..) -> []
    }
  }
  case session.recorded(id) {
    Error(failure) -> #(Rollback, unavailable(failure))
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
      let turn = writable(rules, partition, session)
      let record = fn(outcome) {
        Record(id:, command: body, outcome:, source:, at: now)
      }
      let decision = {
        use state <- result.try(load(rules, turn, For(command)))
        rescue(fn() { rules.decide(state, now, command) })
        |> result.map_error(Crashed)
      }
      case decision {
        Error(unwritten) -> #(Rollback, NotWritten(unwritten))
        // A refusal owed to someone, the sender or an asker, is recorded
        // and sent; one nobody is owed writes nothing, so it is decided
        // again against the state of its next try.
        Ok(Declined(refusal)) ->
          case arrival {
            Delivered(..) -> #(Rollback, Refused(refusal))
            Direct(..) | Asked(..) ->
              case rescue(fn() { rules.refusals.encode(refusal) }) {
                Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
                Ok(text) -> #(
                  Commit(
                    record: record(WasRefused(text)),
                    lines: answering(contract.Refused(text)),
                    timers: [],
                    owes: None,
                    settled: [],
                  ),
                  Refused(refusal),
                )
              }
          }
        Ok(Accepted(apply:, effects:, answer:, settling:)) ->
          case
            rescue(fn() {
              let answer = answer()
              #(answer, rules.answers.encode(answer))
            })
          {
            Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
            Ok(#(answer, text)) ->
              case
                applied(
                  rules,
                  directory,
                  session,
                  turn,
                  partition,
                  id,
                  apply,
                  effects,
                  settling,
                  None,
                )
              {
                Error(answer) -> #(Rollback, answer)
                Ok(Written(lines:, timers:, settled:, ..)) -> #(
                  Commit(
                    record: record(WasApplied(text)),
                    lines: list.append(
                      lines,
                      answering(contract.Answered(text)),
                    ),
                    timers:,
                    owes: None,
                    settled:,
                  ),
                  Applied(answer),
                )
              }
          }
        Ok(Owes(apply:, effects:, settling:)) -> {
          // Owed to whoever is owed the command's outcome: its caller, or
          // its asker; a told command owes nobody.
          let owing = case arrival {
            Direct(..) ->
              Some(backend.Owing(id:, command: body, asked: None, since: now))
            Asked(ask:, root:, depth:) ->
              Some(backend.Owing(
                id:,
                command: body,
                asked: Some(backend.Asked(ask:, root:, depth:)),
                since: now,
              ))
            Delivered(..) -> None
          }
          case
            applied(
              rules,
              directory,
              session,
              turn,
              partition,
              id,
              apply,
              effects,
              settling,
              option.map(owing, fn(owing) { #(owing, command) }),
            )
          {
            Error(answer) -> #(Rollback, answer)
            // Its own effects settled it: answered at once, as accepted.
            Ok(Written(lines:, timers:, settled:, own: Some(#(answer, text)))) -> #(
              Commit(
                record: record(WasApplied(text)),
                lines: list.append(lines, answering(contract.Answered(text))),
                timers:,
                owes: None,
                settled:,
              ),
              Applied(answer),
            )
            Ok(Written(lines:, timers:, settled:, own: None)) -> #(
              Commit(
                record: record(WasOwed),
                lines:,
                timers:,
                owes: owing,
                settled:,
              ),
              Owed,
            )
          }
        }
      }
    }
  }
}

/// A signal's turn: nothing more if its id was recorded before, otherwise
/// what `react` says at `now`. A signal set aside answers `Refused` with
/// the reason: an input not taken, which the system parks as set aside.
fn reacted(
  rules: Rules(state, command, signal, answer, refusal),
  directory: Directory,
  session: Session,
  partition: Partition,
  id: Id,
  signal: signal,
  root: Root,
  now: Timestamp,
  armed: fn() -> Result(List(Timer), Failure),
) -> #(Ending, Answer(Nil, String)) {
  case session.recorded(id) {
    Error(failure) -> #(Rollback, unavailable(failure))
    // An id derived from the work it runs for, taken by a direct command:
    // another's.
    Ok(Some(Record(source: backend.Direct(_), ..))) -> #(Rollback, Conflict)
    // Recorded by a turn of what it came of: this signal's, applied.
    Ok(Some(_)) -> #(backend.Seen, Applied(Nil))
    Ok(None) -> {
      let turn = writable(rules, partition, session)
      let reaction = {
        use state <- result.try(load(rules, turn, Whole))
        rescue(fn() { rules.react(state, now, signal) })
        |> result.map_error(Crashed)
      }
      case reaction {
        Error(unwritten) -> #(Rollback, NotWritten(unwritten))
        // Set aside: nothing is written, and the answer is the one an
        // input not taken gives, which nobody is owed.
        Ok(SetAside(because)) -> #(Rollback, Refused(because))
        Ok(Reacted(apply:, effects:, settling:)) ->
          case
            applied(
              rules,
              directory,
              backend.Session(..session, armed:),
              turn,
              partition,
              id,
              apply,
              effects,
              settling,
              None,
            )
          {
            Error(answer) -> #(Rollback, answer)
            Ok(Written(lines:, timers:, settled:, ..)) -> #(
              Commit(
                record: Record(
                  id:,
                  command: "",
                  outcome: WasApplied(""),
                  source: backend.Derived(root),
                  at: now,
                ),
                lines:,
                timers:,
                owes: None,
                settled:,
              ),
              Applied(Nil),
            )
          }
      }
    }
  }
}

/// The turn's storage handle on its partition.
fn writable(
  rules: Rules(state, command, signal, answer, refusal),
  partition: Partition,
  session: Session,
) -> Turn {
  storage.open(
    context: rules.name,
    partition:,
    native: session.native,
    writable: True,
  )
}

/// What a turn writes beside its record: its lines and timer changes, the
/// answers owed before that it settles, and, when the turn's own command is
/// owed and its own effects settle it, that command's answer and its text.
type Written(answer) {
  Written(
    lines: List(Line),
    timers: List(TimerChange),
    settled: List(Settled),
    own: Option(#(answer, String)),
  )
}

/// The effects written and the changes saved, in the turn, and the answers
/// owed that its effects settle, each answered from the state loaded for
/// its command after the save; or the answer of a turn that writes nothing.
/// `own`: the answer the turn's command is owed, owed before its effects
/// settle anything.
fn applied(
  rules: Rules(state, command, signal, answer, refusal),
  directory: Directory,
  session: Session,
  turn: Turn,
  partition: Partition,
  id: Id,
  apply: fn(Turn) -> Result(Nil, storage.SaveError),
  effects: List(Effect(signal)),
  settling: Settling(state, command, answer),
  own: Option(#(Owing, command)),
) -> Result(Written(answer), Answer(a, r)) {
  use armed <- result.try(armed_signals(rules, effects, session.armed))
  use #(lines, timers) <- result.try(
    effects_written(rules, directory, id, effects, armed)
    |> result.map_error(NotWritten),
  )
  use settles <- result.try(
    settles(rules, partition, effects) |> result.map_error(NotWritten),
  )
  use owed <- result.try(case settles {
    [] -> Ok([])
    _ -> owed_commands(rules, session)
  })
  let owed = case own {
    Some(own) -> list.append(owed, [own])
    None -> owed
  }
  let settled = settled_by(settles, owed)
  use Nil <- result.try(case rescue(fn() { apply(turn) }) {
    Error(reason) -> Error(NotWritten(Crashed(reason)))
    Ok(Error(storage.SaveFailed(_))) -> Error(NotWritten(Unavailable))
    Ok(Ok(Nil)) -> Ok(Nil)
  })
  use answered <- result.map(
    list.try_map(settled, fn(one) {
      let #(owing, command) = one
      use state <- result.try(
        load(rules, turn, For(command)) |> result.map_error(NotWritten),
      )
      case
        rescue(fn() {
          let answer = settling(command, state)
          #(answer, rules.answers.encode(answer))
        })
      {
        Error(reason) -> Error(NotWritten(Crashed(reason)))
        Ok(#(answer, text)) -> Ok(#(owing, answer, text))
      }
    }),
  )
  let #(mine, others) =
    list.partition(answered, fn(one) {
      option.map(own, fn(own) { own.0.id }) == Some({ one.0 }.id)
    })
  Written(
    lines:,
    timers:,
    settled: list.map(others, fn(one) {
      backend.Settled(owing: one.0, answer: one.2)
    }),
    own: case mine {
      [#(_, answer, text), ..] -> Some(#(answer, text))
      [] -> None
    },
  )
}

/// What the effects settle, in their order: a command, by its value, or
/// everything owed (`None`). A settle through another context's inbox, or
/// of a command of another partition, is a defect of the rules.
fn settles(
  rules: Rules(state, command, signal, answer, refusal),
  partition: Partition,
  effects: List(Effect(signal)),
) -> Result(List(Option(command)), NotWritten) {
  list.try_fold(effects, [], fn(settles, effect) {
    case effect {
      effect.Settle(of:, ..) if of != rules.name ->
        Error(Crashed(settle_of_another_context))
      effect.Settle(partition: other, ..) if other != partition ->
        Error(Crashed(settle_of_another_partition))
      effect.Settle(body:, ..) ->
        case rescue(fn() { rules.commands.decode(body) }) {
          Error(reason) -> Error(Crashed(reason))
          Ok(Error(error)) -> Error(Undecodable(error.reason))
          Ok(Ok(command)) -> Ok([Some(command), ..settles])
        }
      effect.SettleAll -> Ok([None, ..settles])
      _ -> Ok(settles)
    }
  })
  |> result.map(list.reverse)
}

/// The answers the partition owes, in the order owed, each with its
/// command read with today's codec. One that cannot be read may be the
/// answer a settle names, so the turn writes nothing.
fn owed_commands(
  rules: Rules(state, command, signal, answer, refusal),
  session: Session,
) -> Result(List(#(Owing, command)), Answer(a, r)) {
  case session.owed() {
    Error(failure) -> Error(unavailable(failure))
    Ok(rows) ->
      list.try_map(rows, fn(owing) {
        case rescue(fn() { rules.commands.decode(owing.command) }) {
          Ok(Ok(command)) -> Ok(#(owing, command))
          Ok(Error(error)) -> Error(undecodable(error))
          Error(reason) -> Error(NotWritten(Crashed(reason)))
        }
      })
  }
}

/// The answers owed that `settles` answer, in the order they are settled:
/// each settle of a command takes the earliest still owed to an equal
/// command, and a settle of everything takes all still owed.
fn settled_by(
  settles: List(Option(command)),
  owed: List(#(Owing, command)),
) -> List(#(Owing, command)) {
  let #(settled, _) =
    list.fold(settles, #([], owed), fn(acc, settle) {
      let #(settled, open) = acc
      case settle {
        None -> #(list.append(settled, open), [])
        Some(command) ->
          case list.split_while(open, fn(one) { one.1 != command }) {
            #(before, [one, ..after]) -> #(
              list.append(settled, [one]),
              list.append(before, after),
            )
            #(_, []) -> #(settled, open)
          }
      }
    })
  settled
}

/// The answer recorded for a command sent again, read with today's codecs.
fn answered_before(
  rules: Rules(state, command, signal, answer, refusal),
  outcome: backend.Outcome,
) -> #(Ending, Answer(answer, refusal)) {
  case outcome {
    WasApplied(text) ->
      case rescue(fn() { rules.answers.decode(text) }) {
        Ok(Ok(answer)) -> #(backend.Seen, Applied(answer))
        Ok(Error(error)) -> #(Rollback, undecodable(error))
        Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
      }
    // Owed still: the answer is a later turn's to write.
    WasOwed -> #(backend.Seen, Owed)
    WasRefused(text) ->
      case rescue(fn() { rules.refusals.decode(text) }) {
        Ok(Ok(refusal)) -> #(backend.Seen, Refused(refusal))
        Ok(Error(error)) -> #(Rollback, undecodable(error))
        Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
      }
  }
}

fn load(
  rules: Rules(state, command, signal, answer, refusal),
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
fn effects_written(
  rules: Rules(state, command, signal, answer, refusal),
  directory: Directory,
  id: Id,
  effects: List(Effect(signal)),
  armed: List(#(String, signal)),
) -> Result(#(List(Line), List(TimerChange)), NotWritten) {
  list.try_fold(effects, #([], []), fn(written, effect) {
    let #(lines, timers) = written
    let line = fn(message) {
      Ok(#([Line(cause: id, message:, depth: 0), ..lines], timers))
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
      // Settled after the save (`applied`): no line of its own.
      effect.Settle(..) | effect.SettleAll -> Ok(written)
      // The timer of a signal is every armed row whose signal reads as an
      // equal value: the rows an earlier format wrote are disarmed, and
      // the signal is armed or disarmed as written today.
      effect.Disarm(signal) -> {
        use #(key, others) <- result.map(signal_keys(rules, armed, signal))
        #(lines, [backend.Disarm(key), ..disarmed(others, timers)])
      }
      effect.Arm(at, signal) -> {
        use #(key, others) <- result.map(signal_keys(rules, armed, signal))
        let arm = backend.Arm(signal: key, due: at, depth: 0)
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

/// A timer's signal as the codec of signals writes it today, the key of
/// its row; and the keys of the other armed rows whose signal is an equal
/// value, written in an earlier format.
fn signal_keys(
  rules: Rules(state, command, signal, answer, refusal),
  armed: List(#(String, signal)),
  signal: signal,
) -> Result(#(String, List(String)), NotWritten) {
  case rescue(fn() { rules.signals.encode(signal) }) {
    Error(reason) -> Error(Crashed(reason))
    Ok(key) ->
      Ok(#(
        key,
        list.filter_map(armed, fn(row) {
          case row.1 == signal && row.0 != key {
            True -> Ok(row.0)
            False -> Error(Nil)
          }
        }),
      ))
  }
}

/// The partition's armed timers, by key, each with its signal read with
/// today's codec: read only when the effects arm or disarm a timer. A row
/// the codec cannot read may be the timer of a signal the effects name,
/// so the turn writes nothing.
fn armed_signals(
  rules: Rules(state, command, signal, answer, refusal),
  effects: List(Effect(signal)),
  armed: fn() -> Result(List(Timer), Failure),
) -> Result(List(#(String, signal)), Answer(a, r)) {
  let timed =
    list.any(effects, fn(effect) {
      case effect {
        effect.Arm(..) | effect.Disarm(..) -> True
        _ -> False
      }
    })
  use <- bool.guard(!timed, Ok([]))
  case armed() {
    Error(failure) -> Error(unavailable(failure))
    Ok(rows) ->
      list.try_map(rows, fn(row) {
        case rescue(fn() { rules.signals.decode(row.signal) }) {
          Ok(Ok(signal)) -> Ok(#(row.signal, signal))
          Ok(Error(error)) -> Error(undecodable(error))
          Error(reason) -> Error(NotWritten(Crashed(reason)))
        }
      })
  }
}

/// A query: the partition's state as committed, outside any turn, and
/// how the partition stands, of the same moment.
pub fn read(
  backend: Backend,
  rules: Rules(state, command, signal, answer, refusal),
  partition: Partition,
) -> Result(#(state, backend.Standing), LoadError) {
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
    Ok(#(loaded, standing)) ->
      from_dynamic(loaded) |> result.map(fn(state) { #(state, standing) })
    Error(failure) -> Error(LoadFailed(failure.reason))
  }
}

fn undecodable(error: DecodeError) -> Answer(answer, refusal) {
  NotWritten(Undecodable(error.reason))
}

/// The answer of a turn whose store did not answer a read: nothing was
/// written.
fn unavailable(_failure: Failure) -> Answer(answer, refusal) {
  NotWritten(Unavailable)
}

/// The answer of a turn that failed: nothing was written, or it is not
/// known whether it was.
fn failed(failure: TurnFailure) -> Answer(answer, refusal) {
  case failure {
    backend.LockNotTaken -> NotWritten(canton.Busy)
    backend.Unanswered(_) -> NotWritten(Unavailable)
    backend.OutcomeUnknown(reason) -> Unknown(reason)
    backend.TurnCrashed(reason) -> NotWritten(Crashed(reason))
    // Nothing was written: what it was entered for is not offered now.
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
