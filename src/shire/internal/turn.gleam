//// One command's turn, written once above the backend port: in its
//// partition's turn, look up the id; if it was decided before, answer as
//// then; otherwise load, decide, evolve, save, write the effects and the
//// record, and commit. Anything that fails or crashes before the commit
//// writes nothing.

import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/timestamp.{type Timestamp}
import shire.{
  type Answer, type NotWritten, Applied, Conflict, Crashed, NotWritten, Owed,
  Refused, Unavailable, Undecodable, Unknown,
}
import shire/backend.{
  type Backend, type Ending, type Line, type Owing, type Session, type Settled,
  type Timer, type TimerChange, type TurnFailure, Commit, Decided, Line, Noted,
  Rollback, WasApplied, WasOwed, WasRefused, result_chain,
}
import shire/contract.{type DecodeError, type Id, type Name, type Partition}
import shire/internal/effect.{type Effect}
import shire/internal/rules.{
  type Accepting, type Rules, type Settling, type Taking, Accepted,
  Owing as Owes, Reacted, Refused as Declined, SetAside,
}
import shire/storage.{
  type LoadError, type Need, type Turn, For, LoadFailed, Unreadable, Whole,
}
import shire/work.{type Chain, type LineId, type TimerId, type Why}

/// Why the rules ask for something a turn cannot do. Each is a defect of
/// the rules, and the same input does it again.
const topic_of_another_state_machine =
  "a fact was announced on a topic another state machine owns"

const ask_without_hearing =
  "an inbox was asked whose answers the state machine declared no hearing for"

const call_without_hearing =
  "an outside was called whose results the state machine declared no hearing for"

const settle_of_another_state_machine =
  "an answer owed was settled through another state machine's inbox"

const settle_of_another_partition =
  "an answer owed was settled for a command of another partition"

/// The inboxes of a system's state machines: the only ones a turn may tell or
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
  /// From a tell that stands in `chain`: no answer is owed.
  Delivered(chain: Chain)
  /// From the ask written as the line `ask`, which stands in `chain`: an
  /// answer is owed to it.
  Asked(ask: LineId, chain: Chain)
}

/// Where a command that arrived so came from, as its record says.
fn source(arrival: Arrival) -> backend.Source {
  case arrival {
    Direct(origin) -> backend.Direct(origin)
    Delivered(chain:) | Asked(chain:, ..) -> backend.Derived(chain)
  }
}

/// What became of a piece of work in its turn, as the turn knows how the
/// work arrived: whoever is owed a command's refusal is answered with it,
/// and what is heard or fires is taken or set aside, never refused.
pub type Verdict {
  /// Taken: applied, owed to be answered later, found taken before, or a
  /// command asked whose refusal or conflict is its asker's answer.
  Took
  /// Not taken, and why: a told command refused, a reaction set aside, a
  /// conflict, past the deepest, or nothing written or not known.
  NotTaken(why: Why(String))
}

/// What a turn entered with a guard did.
pub type Run {
  /// What it was entered for is no longer offered (a delivery whose line
  /// is not its reader's head, a firing whose instance is not the armed
  /// one or not due): nothing ran.
  Moot
  /// Its input ran, to this verdict. `passed`: its commit moved the
  /// delivering reader's place past the line.
  Ran(verdict: Verdict, passed: Bool)
  /// No turn ran, and the verdict came without one (a fact its listener
  /// ignores, a line that cannot become an input): whether what it was
  /// for is still offered was not read.
  Unturned(verdict: Verdict)
}

/// The time of a turn: the instant its guard is checked at, or, for a
/// command sent directly or a call's result stored, the backend's clock
/// read once.
fn time_of(backend: Backend, guard: backend.Guard) -> Timestamp {
  case guard {
    backend.Delivering(now:, ..)
    | backend.Hearing(now:, ..)
    | backend.Firing(now:, ..) -> now
    backend.Unguarded | backend.Storing(_) -> backend.now()
  }
}

/// A turn of `partition`, entered with `guard`, at the time of the guard:
/// `work` gives its ending and what it carries out, which comes back with
/// whether its commit passed the delivering reader's place.
fn turned(
  backend: Backend,
  state_machine: Name,
  partition: Partition,
  id: Id,
  guard: backend.Guard,
  work: fn(Session, Timestamp) -> #(Ending, a),
) -> Result(#(a, Bool), TurnFailure) {
  let now = time_of(backend, guard)
  let delivering = case guard {
    backend.Delivering(..) -> True
    _ -> False
  }
  backend.turn(
    state_machine,
    partition,
    backend.Entry(id:, guard:),
    fn(session) {
      let #(ending, carried) = work(session, now)
      let passed = case ending {
        Commit(..) | backend.Seen -> delivering
        Rollback -> False
      }
      #(ending, to_dynamic(#(carried, passed)))
    },
  )
  |> result.map(from_dynamic)
}

/// What a guarded turn came to.
fn ran(turned: Result(#(Verdict, Bool), TurnFailure)) -> Run {
  case turned {
    Ok(#(verdict, passed)) -> Ran(verdict, passed:)
    Error(backend.NotOffered) -> Moot
    Error(failure) ->
      Ran(
        NotTaken(case failed(failure) {
          Ok(why) -> work.NotWritten(why)
          Error(why) -> work.Unknown(why)
        }),
        passed: False,
      )
  }
}

/// Not taken: nothing was written, for `why`.
fn unwritten(why: NotWritten) -> Verdict {
  NotTaken(work.NotWritten(why))
}

/// Fire `timer`, under `id`, in a turn of its partition: only if, read
/// under the partition's lock, this instance is still the armed one, due by
/// the backend's clock and offered. Its timer is the one its row keeps.
/// A row whose depth is past `deepest` is not taken, and nothing runs.
pub fn fire(
  backend: Backend,
  rules: Rules(state, command, timer, answer, refusal),
  directory: Directory,
  timer: TimerId,
  id: Id,
  deepest: Int,
) -> Run {
  let guard = backend.Firing(timer:, now: backend.now())
  turned(backend, rules.name, timer.partition, id, guard, fn(session, now) {
    case
      list.partition(session.timers, fn(row) { row.signal == timer.signal })
    {
      #([row], _) if row.chain.depth > deepest -> #(
        Rollback,
        NotTaken(work.TooDeep(row.chain.depth)),
      )
      // The instance is spent first: for the timer's own turn its row is
      // fired, and the others stand as they are.
      #([row], others) ->
        fire_armed(
          backend,
          rules,
          directory,
          session,
          timer,
          id,
          row,
          others,
          now,
        )
      // The guard read it armed under the lock.
      _ -> #(Rollback, unwritten(Crashed(timer_moved)))
    }
  })
  |> ran
}

const timer_moved = "the timer moved in its turn"

fn fire_armed(
  backend: Backend,
  rules: Rules(state, command, timer, answer, refusal),
  directory: Directory,
  session: Session,
  timer: TimerId,
  id: Id,
  row: Timer,
  others: List(Timer),
  now: Timestamp,
) -> #(Ending, Verdict) {
  let taking = {
    use timing <- result.try(timing(rules))
    use fired <- result.map(decoded(timing.codec, row.signal))
    fn(state, now) { timing.fire(state, now, fired) }
  }
  case taking {
    Error(why) -> #(Rollback, unwritten(why))
    Ok(taking) -> {
      let #(ending, verdict) =
        reacted(
          backend,
          rules,
          directory,
          backend.Session(..session, timers: [
            backend.Timer(..row, status: backend.Fired),
            ..others
          ]),
          timer.partition,
          id,
          taking,
          row.chain,
          now,
        )
      // A firing that commits spends its instance in the same commit,
      // first, so that the timer it arms again is a new instance.
      let ending = case ending {
        Commit(timers:, ..) ->
          Commit(..ending, timers: [
            backend.Spend(signal: timer.signal, generation: timer.generation),
            ..timers
          ])
        other -> other
      }
      #(ending, verdict)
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
  StoreUnsure(why: shire.Unknown)
}

/// Store what came of the call written as the line `call`, which stands in
/// `chain`, under `id`, in a turn of the partition that called: the result
/// as the call's answer, a line of that partition, with the record of
/// `id`, in one commit that makes the call done; only while the call is
/// not done. The turn begins a new chain (`backend.result_chain`). No rule
/// runs: the answer line is delivered as an ask's answer is.
pub fn store(
  backend: Backend,
  call: LineId,
  id: Id,
  chain: Chain,
  came: contract.Reply(String, String),
) -> Storing {
  let chain = result_chain(chain)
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
            record: Noted(id:, chain:, at: now),
            lines: [backend.answer_line(id, call, came)],
            timers: [],
            owes: None,
            settled: [],
          ),
          Nil,
        )
      },
    )
  case turned {
    Ok(_) -> Stored
    Error(backend.NotOffered) -> AlreadyDone
    Error(failure) ->
      case failed(failure) {
        Ok(why) -> NotStored(why)
        Error(why) -> StoreUnsure(why)
      }
  }
}

/// Send `command` directly, under `id`, with its origin as the plan's codec
/// wrote it, in a turn of its partition: a direct command is its own root,
/// and begins its chain.
pub fn send(
  backend: Backend,
  rules: Rules(state, command, timer, answer, refusal),
  accepts: Accepting(state, command, timer, answer, refusal),
  directory: Directory,
  id: Id,
  command: command,
  origin: String,
) -> Answer(answer, refusal) {
  case
    command_turn(
      backend,
      rules,
      accepts,
      directory,
      id,
      command,
      Direct(origin),
      backend.Unguarded,
    )
  {
    Error(answer) -> answer
    Ok(Ok(#(answer, _))) -> answer
    Ok(Error(failure)) ->
      case failed(failure) {
        Ok(why) -> NotWritten(why)
        Error(why) -> Unknown(why)
      }
  }
}

/// Run `command`, delivered under `id`, in a turn of its partition, as it
/// arrived, if `guard` holds under the partition's lock.
pub fn run(
  backend: Backend,
  rules: Rules(state, command, timer, answer, refusal),
  accepts: Accepting(state, command, timer, answer, refusal),
  directory: Directory,
  id: Id,
  command: command,
  arrival: Arrival,
  guard: backend.Guard,
) -> Run {
  let verdict = verdict(accepts, _, arrival)
  case
    command_turn(
      backend,
      rules,
      accepts,
      directory,
      id,
      command,
      arrival,
      guard,
    )
  {
    Error(answer) -> Unturned(verdict(answer))
    Ok(turned) ->
      result.map(turned, fn(turned) { #(verdict(turned.0), turned.1) })
      |> ran
  }
}

/// What became of a command, by its answer and how it arrived: a refusal
/// or a conflict is the answer of whoever is owed it, a caller or an
/// asker; a command told owes nobody, so it is not taken.
fn verdict(
  accepts: Accepting(state, command, timer, answer, refusal),
  answer: Answer(answer, refusal),
  arrival: Arrival,
) -> Verdict {
  case answer, arrival {
    Applied(_), _ | Owed, _ -> Took
    Refused(_), Direct(..) | Refused(_), Asked(..) -> Took
    Conflict, Direct(..) | Conflict, Asked(..) -> Took
    Refused(refusal), Delivered(..) ->
      case rescue(fn() { accepts.refusals.encode(refusal) }) {
        Ok(text) -> NotTaken(work.Refused(text))
        Error(reason) -> unwritten(Crashed(reason))
      }
    Conflict, Delivered(..) -> NotTaken(work.Conflict)
    NotWritten(why), _ -> unwritten(why)
    Unknown(why), _ -> NotTaken(work.Unknown(why))
  }
}

/// A command's turn, or, if its key or its codec crashes, the answer of no
/// turn.
fn command_turn(
  backend: Backend,
  rules: Rules(state, command, timer, answer, refusal),
  accepts: Accepting(state, command, timer, answer, refusal),
  directory: Directory,
  id: Id,
  command: command,
  arrival: Arrival,
  guard: backend.Guard,
) -> Result(
  Result(#(Answer(answer, refusal), Bool), TurnFailure),
  Answer(answer, refusal),
) {
  case
    rescue(fn() { #(accepts.key(command), accepts.commands.encode(command)) })
  {
    Error(reason) -> Error(NotWritten(Crashed(reason)))
    Ok(#(partition, body)) ->
      Ok(
        turned(backend, rules.name, partition, id, guard, fn(session, now) {
          decided(
            backend,
            rules,
            accepts,
            directory,
            session,
            partition,
            id,
            body,
            command,
            arrival,
            now,
          )
        }),
      )
  }
}

/// Run what was heard, its reaction `taking`, under `id`, in a turn of
/// `partition`, as standing in `chain`, if `guard` holds under the
/// partition's lock.
pub fn react(
  backend: Backend,
  rules: Rules(state, command, timer, answer, refusal),
  directory: Directory,
  id: Id,
  taking: Taking(state, command, timer, answer),
  partition: Partition,
  chain: Chain,
  guard: backend.Guard,
) -> Run {
  turned(backend, rules.name, partition, id, guard, fn(session, now) {
    reacted(
      backend,
      rules,
      directory,
      session,
      partition,
      id,
      taking,
      chain,
      now,
    )
  })
  |> ran
}

/// A command's turn: answered from its record if its id was recorded
/// before, otherwise decided at `now`.
fn decided(
  backend: Backend,
  rules: Rules(state, command, timer, answer, refusal),
  accepts: Accepting(state, command, timer, answer, refusal),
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
      Asked(ask:, ..) -> [backend.answer_line(id, ask, came)]
      Direct(..) | Delivered(..) -> []
    }
  }
  case session.record {
    // The id was used before: for the same command if the one recorded,
    // read with today's codec, is equal to it, whatever text wrote it.
    Some(Decided(command: recorded, outcome:, ..)) ->
      case rescue(fn() { accepts.commands.decode(recorded) }) {
        Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
        Ok(Error(error)) -> #(Rollback, undecodable(error))
        Ok(Ok(recorded)) if recorded != command -> #(Rollback, Conflict)
        Ok(Ok(_)) -> answered_before(accepts, outcome)
      }
    // Recorded by a turn that decided no command: another's.
    Some(Noted(..)) -> #(Rollback, Conflict)
    None -> {
      let turn =
        backend.storage_turn(on: backend, partition:, native: session.native)
      let record = fn(outcome) {
        Decided(id:, command: body, outcome:, source:, at: now)
      }
      let decision = {
        use state <- result.try(load(rules, turn, For(command)))
        rescue(fn() { accepts.decide(state, now, command) })
        |> result.map_error(Crashed)
      }
      case decision {
        Error(why) -> #(Rollback, NotWritten(why))
        // A refusal owed to someone, the sender or an asker, is recorded
        // and sent; one nobody is owed writes nothing, so it is decided
        // again against the state of its next try.
        Ok(Declined(refusal)) ->
          case arrival {
            Delivered(..) -> #(Rollback, Refused(refusal))
            Direct(..) | Asked(..) ->
              case rescue(fn() { accepts.refusals.encode(refusal) }) {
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
              #(answer, accepts.answers.encode(answer))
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
                Error(why) -> #(Rollback, NotWritten(why))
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
              Some(backend.OwedToCaller(id:, command: body, since: now))
            Asked(ask:, chain:) ->
              Some(backend.OwedToAsk(
                id:,
                command: body,
                since: now,
                ask:,
                chain:,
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
            Error(why) -> #(Rollback, NotWritten(why))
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

/// The turn of something heard or of a timer that fired: taken if its id
/// was recorded before, otherwise what its reaction `taking` says at
/// `now`. What is set aside is not taken, for its reason, and nothing is
/// written.
fn reacted(
  backend: Backend,
  rules: Rules(state, command, timer, answer, refusal),
  directory: Directory,
  session: Session,
  partition: Partition,
  id: Id,
  taking: Taking(state, command, timer, answer),
  chain: Chain,
  now: Timestamp,
) -> #(Ending, Verdict) {
  case session.record {
    // An id derived from the work it runs for, taken by a direct command:
    // another's.
    Some(Decided(source: backend.Direct(_), ..)) -> #(
      Rollback,
      NotTaken(work.Conflict),
    )
    // Recorded by a turn of what it came of: this one's, taken.
    Some(_) -> #(backend.Seen, Took)
    None -> {
      let turn =
        backend.storage_turn(on: backend, partition:, native: session.native)
      let reaction = {
        use state <- result.try(load(rules, turn, Whole))
        rescue(fn() { taking(state, now) })
        |> result.map_error(Crashed)
      }
      case reaction {
        Error(why) -> #(Rollback, unwritten(why))
        // Set aside: nothing is written, and nobody is owed a refusal.
        Ok(SetAside(because)) -> #(Rollback, NotTaken(work.SetAside(because)))
        Ok(Reacted(apply:, effects:, settling:)) ->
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
            Error(why) -> #(Rollback, unwritten(why))
            Ok(Written(lines:, timers:, settled:, ..)) -> #(
              Commit(
                record: Noted(id:, chain:, at: now),
                lines:,
                timers:,
                owes: None,
                settled:,
              ),
              Took,
            )
          }
      }
    }
  }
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
  rules: Rules(state, command, timer, answer, refusal),
  directory: Directory,
  session: Session,
  turn: Turn,
  partition: Partition,
  id: Id,
  apply: fn(Turn) -> Result(Nil, storage.SaveError),
  effects: List(Effect(timer)),
  settling: Settling(state, command, answer),
  own: Option(#(Owing, command)),
) -> Result(Written(answer), NotWritten) {
  use #(effects, armed, forgotten) <- result.try(timed(
    rules,
    effects,
    session.timers,
  ))
  use #(lines, timers) <- result.try(effects_written(
    rules,
    directory,
    id,
    effects,
    armed,
  ))
  // The rows a workflow forgets without reading them go first, before
  // any arming of a key.
  let timers = list.append(list.map(forgotten, backend.Disarm), timers)
  use settles <- result.try(settles(rules, partition, effects))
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
    Error(reason) -> Error(Crashed(reason))
    Ok(Error(storage.SaveFailed(_))) -> Error(Unavailable)
    Ok(Ok(Nil)) -> Ok(Nil)
  })
  // A state machine that accepts nothing owes nothing, so settles nothing.
  use answered <- result.map(case rules.accepts {
    None -> Ok([])
    Some(accepts) ->
      list.try_map(settled, fn(one) {
        let #(owing, command) = one
        use state <- result.try(load(rules, turn, For(command)))
        case
          rescue(fn() {
            let answer = settling(command, state)
            #(answer, accepts.answers.encode(answer))
          })
        {
          Error(reason) -> Error(Crashed(reason))
          Ok(#(answer, text)) -> Ok(#(owing, answer, text))
        }
      })
  })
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
/// everything owed (`None`). A settle through another state machine's inbox, or
/// of a command of another partition, is a defect of the rules.
fn settles(
  rules: Rules(state, command, timer, answer, refusal),
  partition: Partition,
  effects: List(Effect(timer)),
) -> Result(List(Option(command)), NotWritten) {
  list.try_fold(effects, [], fn(settles, effect) {
    case effect {
      effect.Settle(of:, ..) if of != rules.name ->
        Error(Crashed(settle_of_another_state_machine))
      effect.Settle(partition: other, ..) if other != partition ->
        Error(Crashed(settle_of_another_partition))
      effect.Settle(body:, ..) -> {
        use accepts <- result.try(accepting(rules))
        use command <- result.map(decoded(accepts.commands, body))
        [Some(command), ..settles]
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
  rules: Rules(state, command, timer, answer, refusal),
  session: Session,
) -> Result(List(#(Owing, command)), NotWritten) {
  case rules.accepts, session.owed() {
    // One that accepts nothing owes nothing.
    None, _ -> Ok([])
    _, Error(_) -> Error(Unavailable)
    Some(accepts), Ok(rows) ->
      list.try_map(rows, fn(owing) {
        decoded(accepts.commands, owing.command)
        |> result.map(fn(command) { #(owing, command) })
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
  accepts: Accepting(state, command, timer, answer, refusal),
  outcome: backend.Outcome,
) -> #(Ending, Answer(answer, refusal)) {
  case outcome {
    WasApplied(text) ->
      case rescue(fn() { accepts.answers.decode(text) }) {
        Ok(Ok(answer)) -> #(backend.Seen, Applied(answer))
        Ok(Error(error)) -> #(Rollback, undecodable(error))
        Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
      }
    // Owed still: the answer is a later turn's to write.
    WasOwed -> #(backend.Seen, Owed)
    WasRefused(text) ->
      case rescue(fn() { accepts.refusals.decode(text) }) {
        Ok(Ok(refusal)) -> #(backend.Seen, Refused(refusal))
        Ok(Error(error)) -> #(Rollback, undecodable(error))
        Error(reason) -> #(Rollback, NotWritten(Crashed(reason)))
      }
  }
}

fn load(
  rules: Rules(state, command, timer, answer, refusal),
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
  rules: Rules(state, command, timer, answer, refusal),
  directory: Directory,
  id: Id,
  effects: List(Effect(timer)),
  armed: List(#(String, timer)),
) -> Result(#(List(Line), List(TimerChange)), NotWritten) {
  list.try_fold(effects, #([], []), fn(written, effect) {
    let #(lines, timers) = written
    let line = fn(message) {
      Ok(#([Line(cause: id, message:), ..lines], timers))
    }
    case effect {
      effect.Announce(of, _, _) if of != rules.name ->
        Error(Crashed(topic_of_another_state_machine))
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
      // Made into its timers' changes before (`timed`).
      effect.Stand(..) -> Ok(written)
      // A timer is every armed row whose key reads as an equal value: the
      // rows an earlier format wrote are disarmed, and the timer is armed
      // or disarmed as written today.
      effect.Disarm(timer) -> {
        use #(key, others) <- result.map(timer_keys(rules, armed, timer))
        #(lines, [backend.Disarm(key), ..disarmed(others, timers)])
      }
      effect.Arm(at, timer) -> {
        use #(key, others) <- result.map(timer_keys(rules, armed, timer))
        let arm = backend.Arm(signal: key, due: at)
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

/// A timer as the codec of timers writes it today, the key of its row; and
/// the keys of the other armed rows whose timer is an equal value, written
/// in an earlier format.
fn timer_keys(
  rules: Rules(state, command, timer, answer, refusal),
  armed: List(#(String, timer)),
  timer: timer,
) -> Result(#(String, List(String)), NotWritten) {
  // One that declared no timers has no timer to arm or disarm.
  use timing <- result.try(option.to_result(
    rules.timers,
    Crashed(rules.arms_nothing),
  ))
  case rescue(fn() { timing.codec.encode(timer) }) {
    Error(reason) -> Error(Crashed(reason))
    Ok(key) ->
      Ok(#(
        key,
        list.filter_map(armed, fn(row) {
          case row.1 == timer && row.0 != key {
            True -> Ok(row.0)
            False -> Error(Nil)
          }
        }),
      ))
  }
}

/// Why a turn that names a timer writes nothing: a row of its partition
/// that does not read may be that timer.
const row_unread = "a timer row that may be the one named does not read: "

fn unread_row(why: NotWritten) -> NotWritten {
  case why {
    Undecodable(reason) -> Undecodable(row_unread <> reason)
    other -> other
  }
}

/// The effects as the turn writes them, the partition's timer rows they
/// need, by key, each read with today's codec, and the keys of the rows
/// that do not read which they forget: rows are read only when the effects
/// arm or disarm a timer, or say where a workflow stands.
///
/// A row that does not read is set aside: its own firing parks, and it
/// holds back only a turn whose effects may name it. An arming or a
/// disarming names a timer by its value, which any armed row that does not
/// read may be, so the turn writes nothing. Where a workflow stands needs
/// no row's value to keep its timers or to rest, and a wait forgets such a
/// row by its key, as a timer it does not declare, unless a deadline it
/// enters is at the instant of such a row that fired: that may be the same
/// deadline, spent, which is never armed again, so the turn writes nothing.
///
/// Where a workflow stands (`effect.Stand`) becomes the disarming and the
/// arming that leave the partition's timers as it says, read against its
/// rows: a deadline is its timer's row at its instant, so one declared at
/// the instant its row holds, armed or fired, is no change, and one that
/// fired is never armed again by being declared again; a timer not
/// declared is disarmed, armed or fired, and forgotten. A move that leaves
/// nothing of the partition armed rests, and settles every answer it owes,
/// after everything else.
fn timed(
  rules: Rules(state, command, timer, answer, refusal),
  effects: List(Effect(timer)),
  rows: List(Timer),
) -> Result(
  #(List(Effect(timer)), List(#(String, timer)), List(String)),
  NotWritten,
) {
  let stands =
    list.any(effects, fn(effect) {
      case effect {
        effect.Stand(..) -> True
        _ -> False
      }
    })
  let names =
    list.any(effects, fn(effect) {
      case effect {
        effect.Arm(..) | effect.Disarm(..) -> True
        _ -> False
      }
    })
  use <- bool.guard(!stands && !names, Ok(#(effects, [], [])))
  // Armed rows always; the fired ones, which remember a spent deadline,
  // only where a workflow stands. Each with its value, or why it has none.
  let rows =
    list.filter(rows, fn(row) {
      row.status == backend.Armed || stands && row.status == backend.Fired
    })
    |> list.map(fn(row) {
      #(row, {
        use timing <- result.try(timing(rules))
        decoded(timing.codec, row.signal)
      })
    })
  let read =
    list.filter_map(rows, fn(one) {
      result.map(one.1, fn(timer) { #(one.0, timer) })
    })
  let unread =
    list.filter_map(rows, fn(one) {
      case one.1 {
        Ok(_) -> Error(Nil)
        Error(why) -> Ok(#(one.0, why))
      }
    })
  use Nil <- result.try(case names, unread {
    True, [#(_, why), ..] -> Error(unread_row(why))
    _, _ -> Ok(Nil)
  })
  use #(effects, rests, forgotten) <- result.map(
    list.try_fold(effects, #([], False, []), fn(acc, effect) {
      case effect {
        effect.Stand(standing) -> {
          use #(changes, armed, forgets) <- result.map(stood(
            standing,
            read,
            unread,
          ))
          #(
            list.append(list.reverse(changes), acc.0),
            !armed,
            list.append(acc.2, forgets),
          )
        }
        other -> Ok(#([other, ..acc.0], acc.1, acc.2))
      }
    }),
  )
  let effects = case rests {
    True -> [effect.SettleAll, ..effects]
    False -> effects
  }
  #(
    list.reverse(effects),
    list.map(read, fn(one) { #({ one.0 }.signal, one.1) }),
    forgotten,
  )
}

/// The disarming and arming that leave the partition's timers, as `read`,
/// where a workflow stands, whether anything of it is armed after them,
/// and the keys of the rows that do not read (`unread`) it forgets.
fn stood(
  standing: effect.Standing(timer),
  read: List(#(Timer, timer)),
  unread: List(#(Timer, NotWritten)),
) -> Result(#(List(Effect(timer)), Bool, List(String)), NotWritten) {
  // The instant a timer's row holds, and whether it is armed there (or
  // fired); an armed row of the value first.
  let held = fn(timer) {
    let rows = list.filter(read, fn(one) { one.1 == timer })
    case list.find(rows, fn(one) { { one.0 }.status == backend.Armed }), rows {
      Ok(#(row, _)), _ -> Ok(#(row.due, True))
      Error(Nil), [#(row, _), ..] -> Ok(#(row.due, False))
      Error(Nil), [] -> Error(Nil)
    }
  }
  let held_timers = list.unique(list.map(read, fn(one) { one.1 }))
  let forgotten = list.map(unread, fn(one) { { one.0 }.signal })
  case standing {
    effect.Keeps -> {
      let armed = fn(row: Timer) { row.status == backend.Armed }
      Ok(
        #(
          [],
          list.any(read, fn(one) { armed(one.0) })
            || list.any(unread, fn(one) { armed(one.0) }),
          [],
        ),
      )
    }
    effect.Rests ->
      Ok(#(list.map(held_timers, effect.Disarm), False, forgotten))
    effect.WaitsOn(deadlines) -> {
      let left =
        list.filter(held_timers, fn(timer) {
          !list.any(deadlines, fn(one) { one.0 == timer })
        })
        |> list.map(effect.Disarm)
      let entered =
        list.filter(deadlines, fn(one) {
          result.map(held(one.0), fn(held) { held.0 }) != Ok(one.1)
        })
      let armed =
        list.any(deadlines, fn(one) { held(one.0) != Ok(#(one.1, False)) })
      let spent =
        list.find(unread, fn(one) {
          { one.0 }.status == backend.Fired
          && list.any(entered, fn(deadline) { deadline.1 == { one.0 }.due })
        })
      case spent {
        Ok(#(_, why)) -> Error(unread_row(why))
        Error(Nil) ->
          Ok(#(
            list.append(
              left,
              list.map(entered, fn(one) { effect.Arm(at: one.1, timer: one.0) }),
            ),
            armed,
            forgotten,
          ))
      }
    }
  }
}

/// A query: the partition's state as committed, outside any turn, and
/// how the partition stands, of the same moment.
pub fn read(
  backend: Backend,
  rules: Rules(state, command, timer, answer, refusal),
  partition: Partition,
) -> Result(#(state, backend.Standing), LoadError) {
  let read =
    backend.query(rules.name, partition, fn(native) {
      let turn = backend.storage_turn(on: backend, partition:, native:)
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

/// The state machine's timers, to read a timer row with: one that declared
/// none reads none.
fn timing(
  rules: Rules(state, command, timer, answer, refusal),
) -> Result(rules.Timing(state, command, timer, answer), NotWritten) {
  option.to_result(rules.timers, Undecodable(rules.arms_nothing))
}

/// The state machine's inbox, for a command: one that accepts nothing has
/// none.
fn accepting(
  rules: Rules(state, command, timer, answer, refusal),
) -> Result(Accepting(state, command, timer, answer, refusal), NotWritten) {
  option.to_result(rules.accepts, Crashed(rules.accepts_nothing))
}

/// `text` read with `codec`: why not, if it does not read or the codec
/// crashes.
fn decoded(codec: contract.Codec(a), text: String) -> Result(a, NotWritten) {
  case rescue(fn() { codec.decode(text) }) {
    Ok(Ok(value)) -> Ok(value)
    Ok(Error(error)) -> Error(Undecodable(error.reason))
    Error(reason) -> Error(Crashed(reason))
  }
}

fn undecodable(error: DecodeError) -> Answer(answer, refusal) {
  NotWritten(Undecodable(error.reason))
}

/// What a turn that failed wrote: nothing, for this reason (`Ok`), or
/// it is not known whether it wrote (`Error`).
fn failed(failure: TurnFailure) -> Result(NotWritten, shire.Unknown) {
  case failure {
    // Nothing was written: what it was entered for is not offered now.
    backend.LockNotTaken | backend.NotOffered -> Ok(shire.Busy)
    backend.Unanswered(_) -> Ok(Unavailable)
    backend.TurnCrashed(reason) -> Ok(Crashed(reason))
    backend.OutcomeUnknown(reason) -> Error(reason)
  }
}

// Foreign functions.

/// The outcome is carried through the port as a `Dynamic` and read back
/// right after, as the type it was put in as.
@external(erlang, "shire_ffi", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "shire_ffi", "identity")
fn from_dynamic(value: Dynamic) -> a

@external(erlang, "shire_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)
