//// Deterministic simulation testing: a seeded scheduler that runs a
//// system on the memory backend and its manual clock, with faults
//// injected around the backend, and checks at the end that nothing fell
//// through. A failure carries its seed and the trace of every choice and
//// every fault, as data, and replays exactly from it.
////
//// ## Faults
////
//// The backend is a record of functions, so faults are a wrapper around
//// any backend (`faulty`), with nothing in the core changed: a fault
//// armed with `inject` is injected into the next operation it matches,
//// and `injected` says which were. A turn can commit and lose its reply,
//// lose its commit, or be refused before it writes; bookkeeping after a
//// turn (a place, a track, a skip) can fail before it
//// is written or lose its answer after; every read can fail; and through
//// `calls`, an outside call can be performed and its answer lost, crash
//// after it was performed, or take long, by the run's clock, while
//// another copy takes work. A call performed twice under one id fails
//// the run: the library never does it.
////
//// ## A run
////
//// A `Scenario` is a system started on the backend the run gives, and a
//// script: the outside world's inputs as data, commands sent with their
//// ids, clock advances, and a person's retries and skips of parked work.
//// The scheduler interleaves the script, in its order, with pending work
//// in any order, and performs work twice, performs stale work, sends a
//// command again under the same id, and moves the clock, so timers fire
//// early or late against deliveries; and it injects faults at the rates
//// given. Then the run quiesces: faults off, the rest of the script sent,
//// the clock moved past every pause and deadline armed, and the pending
//// work drained, until nothing waits; and the reconciliation and the
//// scenario's checks run. Each step costs one of the budget, so a system
//// that never settles ends the run as a `Runaway`.
////
//// ## Determinism
////
//// Every choice comes from the seed, through a generator written here, and
//// is kept in the trace; the clock is the memory backend's manual clock;
//// nothing reads the wall clock, sleeps, or depends on the order of an
//// unordered structure, and a call's performer, run in a process of its
//// own, is waited on before the run goes on. The same seed gives the same trace, and
//// `replay` reruns a failed run's trace exactly.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set.{type Set}
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import shire.{type Answer, Applied, Conflict, NotWritten, Refused, Unknown}
import shire/backend.{type Backend, Backend, LockNotTaken, StoreDown}
import shire/contract.{
  type Id, type Name, type NotDone, type Partition, type Reply, Uncertain,
}
import shire/memory
import shire/system.{
  type Invariant, type OwedAnswer, type ParkedWork, type StateMachine,
  type StoreError, type System, type TryingWork, type Unseen, type View,
  type Violation,
}
import shire/work.{type LineId, type Work}

// Faults.

/// A backend operation other than a turn that a fault can fail.
pub type Operation {
  Survey
  Walk
  Note
  Heads
  Claim
  Advance
  Offered
  BeginCall
  Line
  Track
  KeepTrack
  Unpark
  PassOver
  SetAside
  Recorded
}

/// One fault, injected into the next operation it matches.
pub type Fault {
  /// The next turn commits, and its reply is lost: it answers that its
  /// outcome is unknown.
  LoseReply
  /// The next turn's commit is lost on its way: nothing is written, and it
  /// answers that its outcome is unknown, as a store does whose connection
  /// broke once the commit was sent.
  LoseCommit
  /// The next turn is refused before it writes anything, for `reason`.
  RefuseTurn(reason: TurnRefusal)
  /// The next `operation` fails before it writes anything, as a store
  /// that does not answer: after a turn, it is a crash between the turn
  /// and its bookkeeping.
  Fail(operation: Operation)
  /// The next `operation` is done, and its answer lost: it fails as a
  /// store that does not answer, though what it writes was written, as a
  /// single statement does whose reply never came. Of an operation that
  /// writes (`Note`, `Claim`, `Advance`, `BeginCall`, `KeepTrack`,
  /// `Unpark`, `PassOver`); of a read, it is `Fail`.
  LoseAnswer(operation: Operation)
  /// The next outside call is performed, and its answer lost: it answers
  /// uncertain.
  AnswerUncertain
  /// The next outside call is performed, and what performs it crashes
  /// before it answers.
  CrashAfterPerforming
  /// The next outside call takes `by` to perform: the run's clock moves on
  /// by `by` while it runs, and meanwhile another copy lists work and
  /// performs what it is offered. Within the outside's patience, that copy
  /// must not be offered the call; past it, it stores the call's result
  /// as uncertain, and the late answer is dropped.
  TakeLong(by: Duration)
  /// The next outside call is performed and taken: what it gave is kept
  /// by the hand, and the scheduler completes it later as a step of its
  /// own (`Complete`), before its patience lapses or after, once or again,
  /// with the same result or another, or never.
  TakeCall
}

/// Why a turn is refused before it writes anything.
pub type TurnRefusal {
  /// The partition's lock is not taken.
  LockBusy
  /// The store does not answer.
  NoAnswer
}

/// The hand that injects faults into a backend wrapped by `faulty`.
pub opaque type Faulty {
  Faulty(cell: Cell(Hand), inner: Backend, meanwhile: Cell(fn(Duration) -> Nil))
}

type Cell(a)

/// What the hand holds: the faults armed, those injected, every call
/// performed, and each call performed more than once.
type Hand {
  Hand(
    armed: List(Fault),
    injected: List(Fault),
    called: Set(LineId),
    twice: List(LineId),
    /// The calls taken, the last first: the outside's name, the call, and
    /// what the performer gave.
    taken: List(#(String, LineId, Result(String, NotDone(String)))),
  )
}

/// A backend that behaves as `backend` except for the faults armed in it
/// through the hand it comes with. Only the process that wraps it may use
/// it; `close` lets the hand go.
pub fn faulty(backend: Backend) -> #(Backend, Faulty) {
  let faulty =
    Faulty(
      new_cell(Hand([], [], set.new(), [], [])),
      backend,
      new_cell(fn(_) { Nil }),
    )
  let wrapped =
    Backend(
      ..backend,
      turn: fn(state_machine, partition, entry, work) {
        case take(faulty, is_turn) {
          Some(LoseReply) ->
            case backend.turn(state_machine, partition, entry, work) {
              Ok(_) ->
                Error(
                  backend.OutcomeUnknown(shire.CommitUnanswered(lost_reply)),
                )
              Error(failure) -> Error(failure)
            }
          Some(LoseCommit) ->
            case
              backend.turn(state_machine, partition, entry, fn(session) {
                let #(_, carried) = work(session)
                #(backend.Rollback, carried)
              })
            {
              Ok(_) ->
                Error(
                  backend.OutcomeUnknown(shire.CommitUnanswered(lost_commit)),
                )
              Error(failure) -> Error(failure)
            }
          Some(RefuseTurn(LockBusy)) -> Error(LockNotTaken)
          Some(_) -> Error(backend.Unanswered(injected_failure))
          None -> backend.turn(state_machine, partition, entry, work)
        }
      },
      recorded: fn(state_machine, partition, id) {
        fails(faulty, Recorded, fn() {
          backend.recorded(state_machine, partition, id)
        })
      },
      survey: fn(reader, sources, at_most, claim) {
        fails(faulty, Survey, fn() {
          backend.survey(reader, sources, at_most, claim)
        })
      },
      walk: fn(source, readings, limit) {
        fails(faulty, Walk, fn() { backend.walk(source, readings, limit) })
      },
      note: fn(reader, walked, claim) {
        fails(faulty, Note, fn() { backend.note(reader, walked, claim) })
      },
      heads: fn(source, places) {
        fails(faulty, Heads, fn() { backend.heads(source, places) })
      },
      claim: fn(reader, works, claim) {
        fails(faulty, Claim, fn() { backend.claim(reader, works, claim) })
      },
      advance: fn(reader, line) {
        fails(faulty, Advance, fn() { backend.advance(reader, line) })
      },
      offered: fn(reader, line, at) {
        fails(faulty, Offered, fn() { backend.offered(reader, line, at) })
      },
      begin_call: fn(reader, line, claim) {
        fails(faulty, BeginCall, fn() {
          backend.begin_call(reader, line, claim)
        })
      },
      line: fn(id) { fails(faulty, Line, fn() { backend.line(id) }) },
      track: fn(work) { fails(faulty, Track, fn() { backend.track(work) }) },
      keep_track: fn(work, track) {
        fails(faulty, KeepTrack, fn() { backend.keep_track(work, track) })
      },
      unpark: fn(work, track) {
        fails(faulty, Unpark, fn() { backend.unpark(work, track) })
      },
      pass_over: fn(work, track, owed) {
        fails(faulty, PassOver, fn() { backend.pass_over(work, track, owed) })
      },
      set_aside: fn() { fails(faulty, SetAside, backend.set_aside) },
    )
  #(wrapped, faulty)
}

/// `run`, unless a fault armed fails `operation`: before it runs, or
/// after, its answer lost.
fn fails(
  faulty: Faulty,
  operation: Operation,
  run: fn() -> Result(a, backend.Failure),
) -> Result(a, backend.Failure) {
  case
    take(faulty, fn(fault) {
      fault == Fail(operation) || fault == LoseAnswer(operation)
    })
  {
    Some(Fail(_)) -> Error(StoreDown(injected_failure))
    Some(_) -> {
      let _ = run()
      Error(StoreDown(lost_answer))
    }
    None -> run()
  }
}

const injected_failure = "injected: the store did not answer"

const lost_reply = "injected: the commit's reply was lost"

const lost_commit = "injected: the commit was lost on its way"

const lost_answer = "injected: it was done, and its answer lost"

fn is_turn(fault: Fault) -> Bool {
  case fault {
    LoseReply | LoseCommit | RefuseTurn(..) -> True
    _ -> False
  }
}

/// Arm `faults`, each for the next operation it matches, after those
/// armed already.
pub fn inject(faulty: Faulty, faults: List(Fault)) -> Nil {
  let hand = cell_get(faulty.cell)
  cell_set(faulty.cell, Hand(..hand, armed: list.append(hand.armed, faults)))
}

/// The faults injected since the last call, in the order they were
/// injected. Those armed and not injected are dropped.
pub fn injected(faulty: Faulty) -> List(Fault) {
  let hand = cell_get(faulty.cell)
  cell_set(faulty.cell, Hand(..hand, armed: [], injected: []))
  list.reverse(hand.injected)
}

/// The calls performed, since the last call, more than once.
fn performed_twice(faulty: Faulty) -> List(LineId) {
  let hand = cell_get(faulty.cell)
  cell_set(faulty.cell, Hand(..hand, twice: []))
  list.reverse(hand.twice)
}

/// The calls taken so far, the first first.
fn taken(
  faulty: Faulty,
) -> List(#(String, LineId, Result(String, NotDone(String)))) {
  list.reverse(cell_get(faulty.cell).taken)
}

/// What another copy does while a call takes long, given how long.
fn while_calls_take_long(
  faulty: Faulty,
  meanwhile: fn(Duration) -> Nil,
) -> Nil {
  cell_set(faulty.meanwhile, meanwhile)
}

/// Let the hand go. The wrapped backend must not be used after.
pub fn close(faulty: Faulty) -> Nil {
  cell_drop(faulty.cell)
  cell_drop(faulty.meanwhile)
}

/// Take the first armed fault that `matches`, as injected.
fn take(faulty: Faulty, matches: fn(Fault) -> Bool) -> Option(Fault) {
  let hand = cell_get(faulty.cell)
  case list.split_while(hand.armed, fn(fault) { !matches(fault) }) {
    #(_, []) -> None
    #(before, [fault, ..after]) -> {
      cell_set(
        faulty.cell,
        Hand(..hand, armed: list.append(before, after), injected: [
          fault,
          ..hand.injected
        ]),
      )
      Some(fault)
    }
  }
}

/// The system with its outside calls performed through the hand: an
/// answer lost, a crash after performing, a call that takes long while
/// another copy takes work. A call performed more than once, which the
/// system never does, is noted for the run that holds the hand.
pub fn calls(system: System(origin), faulty: Faulty) -> System(origin) {
  system.around_calls(system, fn(outside, call, perform) {
    let hand = cell_get(faulty.cell)
    cell_set(faulty.cell, case set.contains(hand.called, call) {
      True -> Hand(..hand, twice: [call, ..hand.twice])
      False -> Hand(..hand, called: set.insert(hand.called, call))
    })
    let fault =
      take(faulty, fn(fault) {
        case fault {
          AnswerUncertain | CrashAfterPerforming | TakeLong(..) | TakeCall ->
            True
          _ -> False
        }
      })
    case fault {
      Some(AnswerUncertain) -> {
        let _ = perform()
        system.Finished(Error(Uncertain("injected: the answer was lost")))
      }
      Some(CrashAfterPerforming) -> {
        let _ = perform()
        panic as "injected: crashed after performing"
      }
      Some(TakeLong(by:)) -> {
        let came = perform()
        cell_get(faulty.meanwhile)(by)
        came
      }
      Some(TakeCall) ->
        case perform() {
          system.Finished(came) -> {
            let hand = cell_get(faulty.cell)
            cell_set(
              faulty.cell,
              Hand(..hand, taken: [#(outside, call, came), ..hand.taken]),
            )
            system.Taken
          }
          system.Taken -> system.Taken
        }
      _ -> perform()
    }
  })
}

// Rates.

/// How often each kind of fault is injected: the chance, in percent, that
/// a step arms one of the kind.
pub type Faults {
  Faults(
    /// A turn's commit, or its reply, lost: its outcome unknown.
    lost_replies: Int,
    /// A turn refused before it writes: busy, or the store down.
    refused_turns: Int,
    /// Bookkeeping after a turn fails, before it is written or with its
    /// answer lost after: a place, a track, a skip.
    bookkeeping: Int,
    /// A read fails.
    reads: Int,
    /// An outside call answers uncertain, crashes after performing, or
    /// takes long while another copy takes work.
    outside: Int,
    /// Other copies take work, by weight among the steps: one that dies
    /// with what it took, and one whose every write fails, which keeps
    /// taking work to the end.
    copies: Int,
  )
}

/// No fault at all.
pub fn no_faults() -> Faults {
  Faults(
    lost_replies: 0,
    refused_turns: 0,
    bookkeeping: 0,
    reads: 0,
    outside: 0,
    copies: 0,
  )
}

/// Every kind of fault, often.
pub fn every_fault() -> Faults {
  Faults(
    lost_replies: 10,
    refused_turns: 10,
    bookkeeping: 10,
    reads: 10,
    outside: 20,
    copies: 1,
  )
}

// The script.

/// One input from the outside world.
pub opaque type Input {
  /// A command sent to `state_machine`'s partition by `sender`, under `id` or,
  /// when a person insists past a refusal, a fresh id after it.
  Send(
    state_machine: Name,
    partition: Result(Partition, Nil),
    id: String,
    sender: Sender,
    send: fn(Id) -> Answer(String, String),
  )
  /// The clock moves on.
  Move(by: Duration)
  /// A person retries one piece of parked work.
  RetryParked
  /// A person skips one piece of parked work.
  SkipParked(by: String, because: String)
}

/// Who sends a command, and what they do with its answer.
type Sender {
  /// Sends again, under the same id, until the answer is certain: told
  /// nothing was written, or that the outcome is not known. A refusal is
  /// final.
  Keeps
  /// The same, except that told nothing was written, it may give up.
  MayGiveUp
  /// Sends until it is applied: refused, sends again under a fresh id.
  Insists
}

/// A caller sends `command` under the id `id`, and again under the same
/// id, later, until its answer is certain: told nothing was written, or
/// that the outcome is not known. A refusal is final.
pub fn send(
  state_machine: StateMachine(state, command, timer, answer, refusal, origin),
  id: String,
  origin: origin,
  command: command,
) -> Input {
  sending(state_machine, id, origin, command, Keeps)
}

/// A caller who sends as `send` does, except that told nothing was
/// written, it may give up: whatever it gave up on must never be written.
pub fn attempt(
  state_machine: StateMachine(state, command, timer, answer, refusal, origin),
  id: String,
  origin: origin,
  command: command,
) -> Input {
  sending(state_machine, id, origin, command, MayGiveUp)
}

/// A person sends `command` until it is applied: refused, they send it
/// again later under a fresh id (`id`, then `id~2`, `id~3`, ...), as one
/// who acts when the work is theirs. They never give up.
pub fn insist(
  state_machine: StateMachine(state, command, timer, answer, refusal, origin),
  id: String,
  origin: origin,
  command: command,
) -> Input {
  sending(state_machine, id, origin, command, Insists)
}

fn sending(
  state_machine: StateMachine(state, command, timer, answer, refusal, origin),
  id: String,
  origin: origin,
  command: command,
  sender: Sender,
) -> Input {
  let #(name, partition) = system.address(state_machine, command)
  Send(state_machine: name, partition:, id:, sender:, send: fn(id) {
    system.send(state_machine, id, origin, command) |> written
  })
}

/// The clock moves on by `by`.
pub fn advance(by by: Duration) -> Input {
  Move(by:)
}

/// A person retries one piece of the work parked then, if there is any.
pub fn retry_parked() -> Input {
  RetryParked
}

/// A person skips one piece of the work parked then, if there is any.
pub fn skip_parked(by by: String, because because: String) -> Input {
  SkipParked(by:, because:)
}

/// An answer, with its answer and its refusal as the simulation shows
/// them.
fn written(answer: Answer(answer, refusal)) -> Answer(String, String) {
  case answer {
    Applied(answer) -> Applied(string.inspect(answer))
    shire.Owed -> shire.Owed
    Refused(refusal) -> Refused(string.inspect(refusal))
    Conflict -> Conflict
    NotWritten(why) -> NotWritten(why)
    Unknown(why) -> Unknown(why)
  }
}

// The scenario.

/// A system to simulate, its script, and what is checked of it.
pub opaque type Scenario(origin) {
  Scenario(
    system: System(origin),
    script: List(Input),
    always: List(Invariant),
    finally: List(Invariant),
    watches: List(Watch),
    expected: fn(ParkedWork(String)) -> Bool,
    owing: fn(OwedAnswer) -> Bool,
    same: Option(fn() -> Result(String, Unseen)),
  )
}

/// A check between what a view read at one step and what it reads at the
/// next.
type Watch {
  Watch(name: String, next: fn() -> Result(#(List(String), Watch), Unseen))
}

/// A system started on the backend a run gives, and its script. Nothing
/// is expected parked at the end, and nothing else is checked until
/// added.
pub fn scenario(
  system: System(origin),
  script: List(Input),
) -> Scenario(origin) {
  Scenario(
    system:,
    script:,
    always: [],
    finally: [],
    watches: [],
    expected: fn(_) { False },
    owing: fn(_) { False },
    same: None,
  )
}

/// An invariant that holds after every step, faults and all, and at the
/// end.
pub fn always(
  scenario: Scenario(origin),
  invariant: Invariant,
) -> Scenario(origin) {
  Scenario(..scenario, always: list.append(scenario.always, [invariant]))
}

/// An invariant that holds at the end, once the run quiesced: that every
/// order settled, say.
pub fn finally(
  scenario: Scenario(origin),
  invariant: Invariant,
) -> Scenario(origin) {
  Scenario(..scenario, finally: list.append(scenario.finally, [invariant]))
}

/// A check of how what `view` reads may change from one step to the next:
/// `check` is given it before and after, and says what is wrong.
pub fn between_steps(
  scenario: Scenario(origin),
  named name: String,
  over view: View(a),
  check check: fn(a, a) -> List(String),
) -> Scenario(origin) {
  let watch = watching(name, view, check, None)
  Scenario(..scenario, watches: list.append(scenario.watches, [watch]))
}

fn watching(
  name: String,
  view: View(a),
  check: fn(a, a) -> List(String),
  before: Option(a),
) -> Watch {
  Watch(name:, next: fn() {
    use now <- result.map(system.look(view))
    let wrong = case before {
      None -> []
      Some(before) -> check(before, now)
    }
    #(wrong, watching(name, view, check, Some(now)))
  })
}

/// The work parked at the end that the script expects: anything else
/// parked then fails the run.
pub fn expect_parked(
  scenario: Scenario(origin),
  expected: fn(ParkedWork(String)) -> Bool,
) -> Scenario(origin) {
  Scenario(..scenario, expected:)
}

/// The answers still owed at the end that the script expects: anything
/// else owed then fails the run. Once the clock passed every deadline and
/// every patience, a state machine that settles what it owes owes nothing.
pub fn expect_owed(
  scenario: Scenario(origin),
  expected: fn(OwedAnswer) -> Bool,
) -> Scenario(origin) {
  Scenario(..scenario, owing: expected)
}

/// Declare the scenario insensitive to order: at the end, what `view`
/// reads equals what it reads after a run of the same script in order,
/// without faults, each input followed by all the work it causes. The run
/// in order sends no command a caller of this run gave up on, and takes
/// no person's retry or skip.
pub fn order_insensitive(
  scenario: Scenario(origin),
  view: View(a),
) -> Scenario(origin) {
  Scenario(
    ..scenario,
    same: Some(fn() { system.look(view) |> result.map(string.inspect) }),
  )
}

// Traces and outcomes.

/// One step of a run: what the scheduler did, the faults it armed, and
/// those injected.
pub type Step {
  Step(action: Action, armed: List(Fault), injected: List(Fault))
}

/// What the scheduler did in one step.
pub type Action {
  /// The script's input `index`, counted from 0, in the script's order. A
  /// caller's send gives up if told nothing was written when `gives_up`;
  /// a person's retry or skip takes `parked`, if anything was parked.
  Input(index: Int, gives_up: Bool, parked: Option(Work))
  /// Perform a piece of pending work.
  Perform(work: Work)
  /// Perform again a piece of work seen pending before: done, stale, or
  /// still pending.
  Again(work: Work)
  /// Send again a command whose outcome is not known yet, or that a
  /// person insists on, as the caller would.
  Resend(index: Int, gives_up: Bool)
  /// Send again, under the same id, a command already answered: it must
  /// answer as the first time.
  Repeat(index: Int)
  /// Move the clock on.
  Tick(by: Duration)
  /// Another copy lists work and takes it: `copy` says which.
  Rival(copy: Copy)
  /// The outside completes a call its performer took (`TakeCall`).
  Complete(call: LineId, how: Completing)
}

/// One of the other copies that take work beside the run's.
pub type Copy {
  /// The copy that dies with what it took.
  Dying
  /// The copy whose every write fails, which also tries what it took.
  CannotWrite
}

/// How the outside completes a call it took.
pub type Completing {
  /// With what it gave when it took the call.
  AsGiven
  /// With another result.
  Otherwise
  /// With what it gave, twice over.
  Twice
}

/// Why a run failed.
pub type Problem {
  /// The reconciliation, or an invariant, found it.
  Violated(violation: Violation)
  /// A check between steps found it.
  Changed(check: String, detail: String)
  /// Work parked at the end that the script did not expect.
  ParkedAtEnd(parked: ParkedWork(String))
  /// An answer still owed at the end that the script did not expect.
  OwedAtEnd(owed: OwedAnswer)
  /// Work still tried again at the end, with faults off and the clock past
  /// every pause.
  TryingAtEnd(trying: TryingWork)
  /// A command whose outcome its sender never learned.
  NeverAnswered(state_machine: Name, id: String)
  /// A caller was told nothing was written, gave up, and it was written.
  WrittenThoughNotWritten(state_machine: Name, id: String)
  /// A caller was told `told`, and the record of its id says otherwise.
  NotAsTold(state_machine: Name, id: String, told: Answer(String, String))
  /// The same command, sent again under the same id, answered otherwise.
  AnsweredOtherwise(
    state_machine: Name,
    id: String,
    first: Answer(String, String),
    again: Answer(String, String),
  )
  /// A command was answered as a conflict, though its id was only ever
  /// used for it.
  Conflicted(state_machine: Name, id: String)
  /// An outside call was performed more than once under its id.
  CalledTwice(call: LineId)
  /// A completion answered `Completed`, and the result stored for the
  /// call is another.
  CompletedOtherwise(call: LineId, given: Reply(String, String))
  /// A call has other than exactly one result stored at rest.
  ResultsOfCall(call: LineId, stored: Int)
  /// The end differs from that of the run of the same script in order.
  NotAsInOrder(in_order: String, simulated: String)
  /// The steps ran out before the run quiesced.
  Runaway(budget: Int)
  /// The copy that cannot finish work kept `held` from the others for
  /// longer than two of its claims, as the run came to rest.
  HeldBack(held: List(Work))
  /// The store did not answer a read the run needs, with faults off.
  StoreFailed(error: StoreError)
  /// A view could not be read.
  Unreadable(unseen: Unseen)
}

/// A run that passed.
pub type Passed {
  Passed(
    seed: Int,
    /// The steps taken, the quiescence's included.
    steps: Int,
    /// The faults injected.
    injected: Int,
    /// The work parked at the end, as the script expected.
    parked: Int,
    /// Every choice and fault of the run, in order.
    trace: List(Step),
  )
}

/// A run that failed: how to run it again, at which step it failed, what
/// failed, and every choice and fault up to then.
pub type Failed {
  Failed(
    seed: Int,
    faults: Faults,
    budget: Int,
    /// The backend it ran on, made on the run's manual clock: what a
    /// replay runs on.
    on: fn(memory.Clock) -> Backend,
    /// The steps taken when it failed, the quiescence's included.
    step: Int,
    problems: List(Problem),
    trace: List(Step),
  )
}

/// One line that says what failed and how to run it again.
pub fn describe(failed: Failed) -> String {
  let first = case failed.problems {
    [problem, ..] -> string.inspect(problem)
    [] -> "nothing"
  }
  "seed "
  <> int.to_string(failed.seed)
  <> " failed at step "
  <> int.to_string(failed.step)
  <> " of "
  <> int.to_string(list.length(failed.trace))
  <> " scheduled: "
  <> first
  <> "; run it again with simulation.run(build, seed: "
  <> int.to_string(failed.seed)
  <> ", faults: "
  <> string.inspect(failed.faults)
  <> ", budget: "
  <> int.to_string(failed.budget)
  <> ")"
}

// Running.

/// Run a scenario once: `build` starts its system on the backend given
/// and gives its script; `seed` makes every choice; `faults` says how
/// often each fault is injected; `budget` bounds the steps.
pub fn run(
  build: fn(Backend) -> Scenario(origin),
  seed seed: Int,
  faults faults: Faults,
  budget budget: Int,
) -> Result(Passed, Failed) {
  run_on(build, on: memory.backend, seed:, faults:, budget:)
}

/// Run a scenario once, as `run` does, but on the backend `make` makes on
/// the run's manual clock rather than on the memory backend: to show that
/// a scenario ends the same on another backend. A run is as deterministic
/// as the backend it runs on; the memory backend is the one a run is made
/// for, and the only one a run stops when it ends.
pub fn run_on(
  build: fn(Backend) -> Scenario(origin),
  on make: fn(memory.Clock) -> Backend,
  seed seed: Int,
  faults faults: Faults,
  budget budget: Int,
) -> Result(Passed, Failed) {
  execute(build, make, seed, faults, budget, Seeded(random(seed)))
}

/// Run a failed run again, on the backend it ran on, making exactly the
/// choices and injecting exactly the faults its trace holds, then
/// quiescing as any run does.
pub fn replay(
  build: fn(Backend) -> Scenario(origin),
  failed: Failed,
) -> Result(Passed, Failed) {
  execute(
    build,
    failed.on,
    failed.seed,
    failed.faults,
    failed.budget,
    Replaying(failed.trace),
  )
}

/// Run a scenario with each of `seeds`, until one fails: how many passed,
/// or the first that failed.
pub fn check(
  build: fn(Backend) -> Scenario(origin),
  seeds seeds: List(Int),
  faults faults: Faults,
  budget budget: Int,
) -> Result(Int, Failed) {
  list.try_fold(seeds, 0, fn(passed, seed) {
    run(build, seed:, faults:, budget:) |> result.map(fn(_) { passed + 1 })
  })
}

/// Make a failed run smaller while it still fails: drop every fault, then
/// the steps after the one it failed at, then halves of what is left of
/// its trace, then each fault on its own. A bonus for reading a failure;
/// the result replays as any failure does.
pub fn shrink(
  build: fn(Backend) -> Scenario(origin),
  failed: Failed,
) -> Failed {
  let attempt = fn(failed: Failed, trace: List(Step)) {
    case replay(build, Failed(..failed, trace:)) {
      Error(smaller) -> smaller
      Ok(_) -> failed
    }
  }
  let failed =
    attempt(
      failed,
      list.map(failed.trace, fn(step) { Step(..step, armed: [], injected: []) }),
    )
  let failed = shorter(failed, list.length(failed.trace) / 2, attempt)
  list.index_fold(failed.trace, failed, fn(failed, step, index) {
    case step.armed {
      [] -> failed
      _ ->
        case list.length(failed.trace) > index {
          False -> failed
          True ->
            attempt(
              failed,
              list.index_map(failed.trace, fn(one, at) {
                case at == index {
                  True -> Step(..one, armed: [], injected: [])
                  False -> one
                }
              }),
            )
        }
    }
  })
}

fn shorter(
  failed: Failed,
  drop: Int,
  attempt: fn(Failed, List(Step)) -> Failed,
) -> Failed {
  case drop {
    0 -> failed
    _ -> {
      let length = list.length(failed.trace)
      let smaller = attempt(failed, list.take(failed.trace, length - drop))
      case list.length(smaller.trace) < length {
        True -> shorter(smaller, list.length(smaller.trace) / 2, attempt)
        False -> shorter(failed, drop / 2, attempt)
      }
    }
  }
}

/// Where the choices come from: the seed, or a trace being replayed.
type Source {
  Seeded(Random)
  Replaying(List(Step))
}

/// What a run holds that does not change.
type Sim(origin) {
  Sim(
    system: System(origin),
    /// What makes a backend on a clock: the run's, and the run in order's.
    make: fn(memory.Clock) -> Backend,
    inner: Backend,
    clock: memory.Clock,
    faulty: Faulty,
    scenario: Scenario(origin),
    script: Dict(Int, Input),
    inputs: Int,
    faults: Faults,
    budget: Int,
    /// The other copies, when the faults have them: the one that dies with
    /// what it took, and the one whose every write fails.
    rivals: Option(#(System(origin), System(origin))),
  )
}

/// What a run has done so far.
type State {
  State(
    /// The steps taken, of the budget.
    steps: Int,
    /// The script's next input.
    next: Int,
    /// The steps scheduled, the last first.
    trace: List(Step),
    /// Commands whose sender is to send them again, by the script's
    /// input.
    outstanding: List(#(Int, Awaited)),
    /// The commands answered for good, the last first.
    told: List(Told),
    /// Work seen pending, the last seen first, without repeats.
    seen: List(Work),
    watches: List(Watch),
    /// The faults injected.
    injected: Int,
    /// What the copy whose writes fail was offered the last time it
    /// listed, each with when it was first offered it, without a listing
    /// of its own between that missed it, or a listing of another copy
    /// that included it.
    held: List(#(Work, Timestamp)),
    /// What each completion answered `Completed` gave, the last first.
    completed: List(#(LineId, Reply(String, String))),
  )
}

/// A command its sender is to send again: under the id of `attempt`, and
/// what its sender knows of the sends of that id so far.
type Awaited {
  Awaited(attempt: Int, known: Known)
}

/// What a sender knows of the earlier sends of an attempt's id.
type Known {
  /// None of them may have been written.
  Unwritten
  /// One may have been written, which keeps its sender from giving up on
  /// it.
  MaybeWritten
  /// One was applied and its answer is owed: only `Owed` or `Applied` may
  /// follow.
  AnswerOwed
}

/// The outcome a sender took as final, of an input's attempt.
type Told {
  Told(index: Int, id: String, answer: Answer(String, String))
}

type Stop =
  #(State, List(Problem))

/// The first time the clock of every run reads.
fn t0() -> Timestamp {
  timestamp.from_unix_seconds(1_700_000_000)
}

/// How many times the quiescence moves the clock to the next pause or
/// deadline.
const rounds = 40

/// How much work seen pending a run remembers to perform again.
const remembered = 64

fn execute(
  build: fn(Backend) -> Scenario(origin),
  make: fn(memory.Clock) -> Backend,
  seed: Int,
  faults: Faults,
  budget: Int,
  source: Source,
) -> Result(Passed, Failed) {
  let #(sim, state) = begin(build, make, faults, budget)
  let ran = {
    use state <- result.try(chaos(sim, state, source))
    use state <- result.try(quiesce(sim, state))
    end(sim, state, build)
  }
  let parked = case ran, system.parked(sim.system) {
    Ok(_), Ok(parked) -> list.length(parked)
    _, _ -> 0
  }
  finish(sim)
  case ran {
    Ok(state) ->
      Ok(Passed(
        seed:,
        steps: state.steps,
        injected: state.injected,
        parked:,
        trace: list.reverse(state.trace),
      ))
    Error(#(state, problems)) ->
      Error(Failed(
        seed:,
        faults:,
        budget:,
        on: make,
        step: state.steps,
        problems:,
        trace: list.reverse(state.trace),
      ))
  }
}

fn begin(
  build: fn(Backend) -> Scenario(origin),
  make: fn(memory.Clock) -> Backend,
  faults: Faults,
  budget: Int,
) -> #(Sim(origin), State) {
  let clock = memory.clock(at: t0())
  let inner = make(clock)
  let #(wrapped, faulty) = faulty(inner)
  let scenario = build(wrapped)
  let system = calls(scenario.system, faulty)
  // While a call takes long, the clock moves on, and another copy lists
  // work and performs what it is offered.
  let other = system.copy_on(system, wrapped)
  while_calls_take_long(faulty, fn(by) {
    memory.advance(clock, by:)
    case system.pending(other, at_most: 3) {
      Ok(listed) ->
        list.each(listed, fn(work) {
          let _ = system.perform(other, work)
          Nil
        })
      Error(_) -> Nil
    }
  })
  let rivals = case faults.copies > 0 {
    False -> None
    True ->
      Some(#(
        system.copy_on(system, wrapped),
        system.copy_on(system, cannot_write(wrapped)),
      ))
  }
  let sim =
    Sim(
      system:,
      rivals:,
      make:,
      inner:,
      clock:,
      faulty:,
      scenario:,
      script: list.index_map(scenario.script, fn(input, index) {
        #(index, input)
      })
        |> dict.from_list,
      inputs: list.length(scenario.script),
      faults:,
      budget:,
    )
  #(sim, State(0, 0, [], [], [], [], scenario.watches, 0, [], []))
}

fn finish(sim: Sim(origin)) -> Nil {
  let _ = memory.stop(sim.inner)
  close(sim.faulty)
}

// The scheduled part, with faults.

fn chaos(
  sim: Sim(origin),
  state: State,
  source: Source,
) -> Result(State, Stop) {
  case source {
    Replaying([]) -> Ok(state)
    Replaying([step, ..rest]) -> {
      // As the seeded run does before each step: pending notes and claims
      // what it offers, which the step's work then runs under.
      use pending <- result.try(listed(
        state,
        system.pending(sim.system, at_most: 1000),
      ))
      let state =
        State(
          ..offered_elsewhere(state, pending),
          seen: remember(state.seen, pending),
        )
      use state <- result.try(take_step(sim, state, step.action, step.armed))
      chaos(sim, state, Replaying(rest))
    }
    Seeded(random) -> {
      use <- bool.guard(
        state.steps >= sim.budget,
        Error(#(state, [Runaway(sim.budget)])),
      )
      use pending <- result.try(listed(
        state,
        system.pending(sim.system, at_most: 1000),
      ))
      let state =
        State(
          ..offered_elsewhere(state, pending),
          seen: remember(state.seen, pending),
        )
      case state.next >= sim.inputs && pending == [] {
        True -> Ok(state)
        False -> {
          use #(action, random) <- result.try(choose(
            sim,
            state,
            pending,
            random,
          ))
          let #(armed, random) = arm(sim.faults, random)
          use state <- result.try(take_step(sim, state, action, armed))
          chaos(sim, state, Seeded(random))
        }
      }
    }
  }
}

fn listed(state: State, listing: Result(a, StoreError)) -> Result(a, Stop) {
  result.map_error(listing, fn(error) { #(state, [StoreFailed(error)]) })
}

fn remember(seen: List(Work), pending: List(Work)) -> List(Work) {
  list.fold(pending, seen, fn(seen, work) {
    case list.contains(seen, work) {
      True -> seen
      False -> [work, ..seen]
    }
  })
  |> list.take(remembered)
}

/// The next action, by weight among those possible now.
fn choose(
  sim: Sim(origin),
  state: State,
  pending: List(Work),
  random: Random,
) -> Result(#(Action, Random), Stop) {
  let scripted = state.next < sim.inputs
  let told = list.filter(state.told, fn(told) { repeatable(told.answer) })
  let kinds =
    [
      #(4, scripted, "input"),
      #(8, pending != [], "perform"),
      #(1, state.seen != [], "again"),
      #(2, state.outstanding != [], "resend"),
      #(1, told != [], "repeat"),
      #(1, scripted, "tick"),
      #(sim.faults.copies, option.is_some(sim.rivals), "rival"),
      #(2, taken(sim.faulty) != [], "complete"),
    ]
    |> list.filter_map(fn(kind) {
      case kind.1 {
        True -> Ok(#(kind.0, kind.2))
        False -> Error(Nil)
      }
    })
  let #(kind, random) = weighted(random, kinds)
  case kind {
    "input" -> {
      let #(gives_up, random) = below(random, 3)
      case dict.get(sim.script, state.next) {
        Ok(RetryParked) | Ok(SkipParked(..)) -> {
          use parked <- result.map(listed(state, system.parked(sim.system)))
          case parked {
            [] -> #(Input(state.next, False, None), random)
            _ -> {
              let #(one, random) = pick(random, parked)
              #(Input(state.next, False, Some(one.work)), random)
            }
          }
        }
        _ -> Ok(#(Input(state.next, gives_up == 0, None), random))
      }
    }
    "perform" -> {
      let #(work, random) = pick(random, pending)
      Ok(#(Perform(work), random))
    }
    "again" -> {
      let #(work, random) = pick(random, state.seen)
      Ok(#(Again(work), random))
    }
    "resend" -> {
      let #(one, random) = pick(random, state.outstanding)
      let #(gives_up, random) = below(random, 3)
      Ok(#(Resend(one.0, gives_up == 0), random))
    }
    "repeat" -> {
      let #(one, random) = pick(random, told)
      Ok(#(Repeat(one.index), random))
    }
    "rival" -> {
      let #(copy, random) = pick(random, [Dying, CannotWrite])
      Ok(#(Rival(copy), random))
    }
    "complete" -> {
      let #(one, random) = pick(random, taken(sim.faulty))
      let #(how, random) = pick(random, [AsGiven, AsGiven, Otherwise, Twice])
      Ok(#(Complete(one.1, how), random))
    }
    _ -> {
      let #(by, random) = pick(random, ticks())
      Ok(#(Tick(by), random))
    }
  }
}

fn ticks() -> List(Duration) {
  [
    duration.seconds(1),
    duration.seconds(10),
    duration.minutes(1),
    duration.minutes(5),
    duration.minutes(30),
    duration.hours(2),
    duration.hours(50),
  ]
}

/// Whether an answer taken as final can be asked for again and must
/// come back the same.
fn repeatable(answer: Answer(String, String)) -> Bool {
  case answer {
    Applied(_) | Refused(_) -> True
    _ -> False
  }
}

/// The faults one step arms, by the rates.
fn arm(faults: Faults, random: Random) -> #(List(Fault), Random) {
  let kinds = [
    #(faults.lost_replies, [LoseReply, LoseCommit]),
    #(faults.refused_turns, [RefuseTurn(LockBusy), RefuseTurn(NoAnswer)]),
    #(faults.bookkeeping, [
      Fail(Advance),
      Fail(KeepTrack),
      Fail(Note),
      LoseAnswer(Advance),
      LoseAnswer(KeepTrack),
      LoseAnswer(Unpark),
      LoseAnswer(PassOver),
      LoseAnswer(Note),
      LoseAnswer(Claim),
      Fail(BeginCall),
      LoseAnswer(BeginCall),
    ]),
    #(faults.reads, [
      Fail(Survey),
      Fail(Walk),
      Fail(Heads),
      Fail(Line),
      Fail(Offered),
      Fail(Track),
      Fail(Recorded),
      Fail(SetAside),
      Fail(Unpark),
      Fail(PassOver),
    ]),
    #(faults.outside, [
      AnswerUncertain,
      CrashAfterPerforming,
      TakeLong(duration.seconds(40)),
      TakeLong(duration.minutes(10)),
      TakeLong(duration.hours(3)),
      TakeCall,
      TakeCall,
    ]),
  ]
  list.fold(kinds, #([], random), fn(acc, kind) {
    let #(armed, random) = acc
    let #(roll, random) = below(random, 100)
    case roll < kind.0 {
      False -> #(armed, random)
      True -> {
        let #(fault, random) = pick(random, kind.1)
        #(list.append(armed, [fault]), random)
      }
    }
  })
}

/// Take one step: arm its faults, act, and check what holds after every
/// step.
fn take_step(
  sim: Sim(origin),
  state: State,
  action: Action,
  armed: List(Fault),
) -> Result(State, Stop) {
  inject(sim.faulty, armed)
  let #(state, problems) = act(sim, state, action)
  let injected = injected(sim.faulty)
  let state =
    State(
      ..state,
      steps: state.steps + 1,
      trace: [Step(action, armed, injected), ..state.trace],
      injected: state.injected + list.length(injected),
    )
  let again = performed_twice(sim.faulty) |> list.map(CalledTwice)
  use #(state, held) <- result.try(holds(sim, state))
  case list.flatten([problems, again, held]) {
    [] -> Ok(state)
    problems -> Error(#(state, problems))
  }
}

/// What is wrong after a step: an invariant that does not hold, or a
/// change between steps that should not be.
fn holds(
  sim: Sim(origin),
  state: State,
) -> Result(#(State, List(Problem)), Stop) {
  use broken <- result.try(
    list.try_map(sim.scenario.always, system.check)
    |> result.map(list.flatten)
    |> listed(state, _),
  )
  let watched =
    list.map(state.watches, fn(watch) {
      case watch.next() {
        Ok(#(wrong, next)) -> #(next, list.map(wrong, Changed(watch.name, _)))
        Error(unseen) -> #(watch, [Unreadable(unseen)])
      }
    })
  let state = State(..state, watches: list.map(watched, fn(one) { one.0 }))
  Ok(#(
    state,
    list.append(
      list.map(broken, Violated),
      list.flat_map(watched, fn(one) { one.1 }),
    ),
  ))
}

/// Do what an action says.
fn act(
  sim: Sim(origin),
  state: State,
  action: Action,
) -> #(State, List(Problem)) {
  case action {
    Input(index:, gives_up:, parked:) -> {
      let state = State(..state, next: index + 1)
      case dict.get(sim.script, index) {
        Ok(Send(..)) ->
          sent(sim, state, index, Awaited(1, Unwritten), gives_up, False)
        Ok(Move(by:)) -> {
          memory.advance(sim.clock, by:)
          #(state, [])
        }
        Ok(RetryParked) -> {
          case parked {
            Some(work) -> {
              let _ = system.retry(sim.system, work)
              Nil
            }
            None -> Nil
          }
          #(state, [])
        }
        Ok(SkipParked(by:, because:)) -> {
          case parked {
            Some(work) -> {
              let _ = system.skip(sim.system, work, by:, because:)
              Nil
            }
            None -> Nil
          }
          #(state, [])
        }
        Error(Nil) -> #(state, [])
      }
    }
    Perform(work) | Again(work) -> {
      let _ = system.perform(sim.system, work)
      #(state, [])
    }
    Resend(index:, gives_up:) ->
      case list.key_find(state.outstanding, index) {
        Ok(owed) -> sent(sim, state, index, owed, gives_up, False)
        Error(Nil) -> #(state, [])
      }
    Repeat(index:) -> repeated(sim, state, index)
    Tick(by:) -> {
      memory.advance(sim.clock, by:)
      #(state, [])
    }
    Rival(copy:) -> #(rival(sim, state, copy, 3), [])
    Complete(call:, how:) ->
      case list.find(taken(sim.faulty), fn(one) { one.1 == call }) {
        Error(Nil) -> #(state, [])
        Ok(#(outside, _, given)) -> {
          let id =
            contract.call_id(
              of: call.of,
              partition: call.partition,
              seq: call.seq,
            )
          let came = case how {
            Otherwise -> Error(Uncertain("completed otherwise"))
            AsGiven | Twice -> given
          }
          let times = case how {
            Twice -> 2
            _ -> 1
          }
          let completed =
            list.repeat(Nil, times)
            |> list.filter_map(fn(_) {
              case system.complete_written(sim.system, outside, id, came) {
                system.Completed -> Ok(#(call, written_reply(came)))
                _ -> Error(Nil)
              }
            })
          #(
            State(..state, completed: list.append(completed, state.completed)),
            [],
          )
        }
      }
  }
}

/// A call's result as its answer line keeps it.
fn written_reply(
  came: Result(String, NotDone(String)),
) -> Reply(String, String) {
  case came {
    Ok(output) -> contract.Answered(output)
    Error(not_done) -> contract.Refused(contract.not_done_text(not_done))
  }
}

/// Each completion answered `Completed` whose call's stored result is
/// another, and each call with other than exactly one result stored.
fn call_results(sim: Sim(origin), state: State) -> Result(List(Problem), Stop) {
  use contents <- result.map(
    list.try_map(system.names(sim.system), fn(name) {
      sim.inner.contents(name, None)
    })
    |> result.map(list.flatten)
    |> result.map_error(fn(failure) {
      #(state, [StoreFailed(system.StoreError(string.inspect(failure)))])
    }),
  )
  let lines = list.flat_map(contents, fn(one) { one.lines })
  let stored = fn(call: LineId) {
    list.filter_map(lines, fn(line) {
      case line.message {
        backend.Answer(ask:, came:) if ask == call -> Ok(came)
        _ -> Error(Nil)
      }
    })
  }
  let counts =
    list.filter_map(lines, fn(line) {
      case line.message {
        backend.Call(..) ->
          case list.length(stored(line.id)) {
            1 -> Error(Nil)
            n -> Ok(ResultsOfCall(line.id, n))
          }
        _ -> Error(Nil)
      }
    })
  let otherwise =
    list.filter_map(state.completed, fn(one) {
      case stored(one.0) {
        [came] if came == one.1 -> Error(Nil)
        _ -> Ok(CompletedOtherwise(one.0, one.1))
      }
    })
  list.append(counts, list.unique(otherwise))
}

/// Another copy lists at most `at_most` pieces of work: the one that dies
/// leaves it; the one whose every write fails tries each.
fn rival(sim: Sim(origin), state: State, copy: Copy, at_most: Int) -> State {
  case sim.rivals, copy {
    None, _ -> state
    Some(#(dying, _)), Dying ->
      case system.pending(dying, at_most:) {
        Ok(listed) -> offered_elsewhere(state, listed)
        Error(_) -> state
      }
    Some(#(_, broken)), CannotWrite -> {
      let listed = system.pending(broken, at_most:) |> result.unwrap([])
      let now = memory.now(sim.clock)
      let held =
        list.map(listed, fn(work) {
          #(work, list.key_find(state.held, work) |> result.unwrap(now))
        })
      list.each(listed, fn(work) {
        let _ = system.perform(broken, work)
        Nil
      })
      State(..state, held:)
    }
  }
}

/// Forget, of the work the copy whose writes fail holds, what another
/// copy was just offered: once a lease lapses the work is offered to every
/// other copy at once, so the copy that cannot write no longer holds it
/// back, whenever it lists it again.
fn offered_elsewhere(state: State, listed: List(Work)) -> State {
  State(
    ..state,
    held: list.filter(state.held, fn(one) { !list.contains(listed, one.0) }),
  )
}

/// The backend of a copy whose every write fails, as one whose store
/// connections the server closed while its reads still find others: its
/// turns, and the bookkeeping that would let its work go.
fn cannot_write(inner: Backend) -> Backend {
  let down = fn() { StoreDown("this copy cannot write") }
  Backend(
    ..inner,
    turn: fn(_, _, _, _) { Error(backend.Unanswered(down().reason)) },
    keep_track: fn(_, _) { Error(down()) },
    advance: fn(_, _) { Error(down()) },
    begin_call: fn(_, _, _) { Error(down()) },
    release: fn(_, _) { Error(down()) },
    unpark: fn(_, _) { Error(down()) },
    pass_over: fn(_, _, _) { Error(down()) },
  )
}

/// The id of an input's attempt: its own, then a fresh one after each
/// refusal a person insists past.
fn attempt_id(id: String, attempt: Int) -> String {
  case attempt {
    1 -> id
    _ -> id <> "~" <> int.to_string(attempt)
  }
}

/// Send an input's attempt, and act on its answer as its sender would:
/// one who may give up does so if `gives_up`, and a person takes a
/// refusal as final when the system is `at_rest`.
fn sent(
  sim: Sim(origin),
  state: State,
  index: Int,
  awaited: Awaited,
  gives_up: Bool,
  at_rest: Bool,
) -> #(State, List(Problem)) {
  let Awaited(attempt:, known:) = awaited
  case dict.get(sim.script, index) {
    Ok(Send(state_machine:, id:, sender:, send:, ..)) -> {
      let id = attempt_id(id, attempt)
      let answer = send(contract.id(id))
      let state =
        State(
          ..state,
          outstanding: list.filter(state.outstanding, fn(one) { one.0 != index }),
        )
      let again = fn(awaited) {
        State(
          ..state,
          outstanding: list.append(state.outstanding, [#(index, awaited)]),
        )
      }
      let told = fn(answer) {
        State(..state, told: [Told(index, id, answer), ..state.told])
      }
      case answer {
        Applied(_) -> #(told(answer), [])
        // Applied, its answer owed: sent again until it is settled.
        shire.Owed -> #(again(Awaited(attempt, AnswerOwed)), [])
        // Once owed, the answer is the settling turn's: never a refusal or
        // a conflict.
        Refused(_) | Conflict if known == AnswerOwed -> #(state, [
          AnsweredOtherwise(state_machine, id, shire.Owed, answer),
        ])
        Refused(_) if sender == Insists && !at_rest -> #(
          again(Awaited(attempt + 1, Unwritten)),
          [],
        )
        Refused(_) -> #(told(answer), [])
        Conflict -> #(state, [Conflicted(state_machine, id)])
        Unknown(_) -> #(again(Awaited(attempt, doubted(known))), [])
        NotWritten(_) if gives_up && sender == MayGiveUp && known == Unwritten -> #(
          told(answer),
          [],
        )
        NotWritten(_) -> #(again(awaited), [])
      }
    }
    _ -> #(state, [])
  }
}

/// What a sender knows once a send's outcome is unknown: that it may have
/// been written, unless its answer is already owed.
fn doubted(known: Known) -> Known {
  case known {
    Unwritten -> MaybeWritten
    MaybeWritten | AnswerOwed -> known
  }
}

/// Send again, under the same id, a command already answered for good:
/// unless the store fails it now, it answers as the first time.
fn repeated(
  sim: Sim(origin),
  state: State,
  index: Int,
) -> #(State, List(Problem)) {
  case
    list.find(state.told, fn(told) {
      told.index == index && repeatable(told.answer)
    }),
    dict.get(sim.script, index)
  {
    Ok(told), Ok(Send(state_machine:, send:, ..)) -> {
      let again = send(contract.id(told.id))
      case again {
        NotWritten(_) | Unknown(_) -> #(state, [])
        _ if again == told.answer -> #(state, [])
        _ -> #(state, [
          AnsweredOtherwise(state_machine, told.id, told.answer, again),
        ])
      }
    }
    _, _ -> #(state, [])
  }
}

// Quiescence, without faults.

fn quiesce(sim: Sim(origin), state: State) -> Result(State, Stop) {
  inject(sim.faulty, [])
  use state <- result.try(rest_of_script(sim, state))
  settle_rounds(sim, state, 0)
}

/// Send the inputs the schedule did not reach, in order, each followed by
/// all the work it causes. A person's retry or skip takes the first work
/// parked.
fn rest_of_script(sim: Sim(origin), state: State) -> Result(State, Stop) {
  case state.next < sim.inputs {
    False -> Ok(state)
    True -> {
      use parked <- result.try(listed(state, system.parked(sim.system)))
      let parked = list.first(parked) |> option.from_result
      let #(state, problems) =
        act(
          sim,
          state,
          Input(state.next, False, option.map(parked, fn(one) { one.work })),
        )
      use <- bool.guard(problems != [], Error(#(state, problems)))
      use state <- result.try(drain(sim, state))
      rest_of_script(sim, state)
    }
  }
}

fn settle_rounds(
  sim: Sim(origin),
  state: State,
  round: Int,
) -> Result(State, Stop) {
  // The copy that cannot finish its work keeps trying to the end.
  let state = rival(sim, state, CannotWrite, 1000)
  use state <- result.try(drain(sim, state))
  use state <- result.try(resend_all(sim, state, False))
  use state <- result.try(drain(sim, state))
  use #(state, problems) <- result.try(holds(sim, state))
  use <- bool.guard(problems != [], Error(#(state, problems)))
  // Work it was offered without a break for two of its claims: no other
  // copy was offered it after the first one lapsed.
  let too_long =
    timestamp.subtract(memory.now(sim.clock), {
      let claim = system.claim_of(sim.system)
      duration.add(claim, claim)
    })
  let held_back =
    list.filter_map(state.held, fn(one) {
      case timestamp.compare(one.1, too_long) {
        order.Gt -> Error(Nil)
        _ -> Ok(one.0)
      }
    })
  use <- bool.guard(held_back != [], Error(#(state, [HeldBack(held_back)])))
  use <- bool.guard(round >= rounds, Ok(state))
  use wake <- result.try(listed(state, system.next_wake(sim.system)))
  case wake {
    None ->
      case list.any(state.outstanding, fn(one) { insists(sim, one.0) }) {
        False -> Ok(state)
        // Nothing will change by itself any more: a person still refused
        // now takes the refusal as final.
        True -> {
          use state <- result.try(resend_all(sim, state, True))
          settle_rounds(sim, state, round + 1)
        }
      }
    Some(at) -> {
      case timestamp.compare(at, memory.now(sim.clock)) {
        order.Gt -> memory.set(sim.clock, to: at)
        _ -> Nil
      }
      settle_rounds(sim, state, round + 1)
    }
  }
}

/// Whether the input `index` is sent by a person who insists.
fn insists(sim: Sim(origin), index: Int) -> Bool {
  case dict.get(sim.script, index) {
    Ok(Send(sender: Insists, ..)) -> True
    _ -> False
  }
}

/// Send again, once, every command whose sender still waits on it; when
/// `at_rest`, a person refused takes the refusal as final.
fn resend_all(
  sim: Sim(origin),
  state: State,
  at_rest: Bool,
) -> Result(State, Stop) {
  list.try_fold(state.outstanding, state, fn(state, one) {
    let #(state, problems) = sent(sim, state, one.0, one.1, False, at_rest)
    case problems {
      [] -> Ok(State(..state, steps: state.steps + 1))
      _ -> Error(#(state, problems))
    }
  })
}

/// Perform pending work until nothing is pending, each piece at most once.
fn drain(sim: Sim(origin), state: State) -> Result(State, Stop) {
  drain_from(sim, state, set.new())
}

fn drain_from(
  sim: Sim(origin),
  state: State,
  done: Set(Work),
) -> Result(State, Stop) {
  use <- bool.guard(
    state.steps >= sim.budget,
    Error(#(state, [Runaway(sim.budget)])),
  )
  use pending <- result.try(listed(
    state,
    system.pending(sim.system, at_most: 1000),
  ))
  let state = offered_elsewhere(state, pending)
  case list.find(pending, fn(work) { !set.contains(done, work) }) {
    Error(Nil) -> Ok(state)
    Ok(work) -> {
      let _ = system.perform(sim.system, work)
      let state = State(..state, steps: state.steps + 1)
      case performed_twice(sim.faulty) {
        [] -> drain_from(sim, state, set.insert(done, work))
        again -> Error(#(state, list.map(again, CalledTwice)))
      }
    }
  }
}

// The end.

fn end(
  sim: Sim(origin),
  state: State,
  build: fn(Backend) -> Scenario(origin),
) -> Result(State, Stop) {
  let scenario = sim.scenario
  use report <- result.try(listed(
    state,
    system.reconcile(
      sim.system,
      duration.seconds(0),
      list.append(scenario.always, scenario.finally),
    ),
  ))
  let unexpected =
    list.filter(report.parked, fn(parked) { !scenario.expected(parked) })
  let owing =
    list.filter(report.owed, fn(owed) { !scenario.owing(owed) })
    |> list.map(OwedAtEnd)
  // A command still owed is the owed answers' to report.
  let unanswered =
    list.filter_map(state.outstanding, fn(one) {
      case dict.get(sim.script, one.0), one.1 {
        _, Awaited(known: AnswerOwed, ..) -> Error(Nil)
        Ok(Send(state_machine:, id:, ..)), _ ->
          Ok(NeverAnswered(state_machine, attempt_id(id, { one.1 }.attempt)))
        _, _ -> Error(Nil)
      }
    })
  use told <- result.try(told_checks(sim, state))
  use calls <- result.try(call_results(sim, state))
  use same <- result.try(same_as_in_order(sim, state, build))
  case
    list.flatten([
      list.map(report.violations, Violated),
      list.map(unexpected, ParkedAtEnd),
      owing,
      list.map(report.trying, TryingAtEnd),
      unanswered,
      told,
      calls,
      same,
    ])
  {
    [] -> Ok(state)
    problems -> Error(#(state, problems))
  }
}

/// Each command whose record says otherwise than its sender was told.
fn told_checks(sim: Sim(origin), state: State) -> Result(List(Problem), Stop) {
  list.reverse(state.told)
  |> list.try_map(fn(told) {
    case dict.get(sim.script, told.index) {
      Ok(Send(state_machine:, partition: Ok(partition), ..)) -> {
        let recorded =
          sim.inner.recorded(state_machine, partition, contract.id(told.id))
        case recorded, told.answer {
          Error(failure), _ ->
            Error(
              #(state, [StoreFailed(system.StoreError(string.inspect(failure)))]),
            )
          Ok(Some(backend.Decided(outcome: backend.WasApplied(_), ..))),
            Applied(_)
          | Ok(Some(backend.Decided(outcome: backend.WasRefused(_), ..))),
            Refused(_)
          | Ok(None), NotWritten(_)
          -> Ok([])
          Ok(Some(_)), NotWritten(_) ->
            Ok([WrittenThoughNotWritten(state_machine, told.id)])
          _, answer -> Ok([NotAsTold(state_machine, told.id, answer)])
        }
      }
      _ -> Ok([])
    }
  })
  |> result.map(list.flatten)
}

/// For a scenario insensitive to order: whether its end is that of the
/// same script run in order without faults.
fn same_as_in_order(
  sim: Sim(origin),
  state: State,
  build: fn(Backend) -> Scenario(origin),
) -> Result(List(Problem), Stop) {
  case sim.scenario.same {
    None -> Ok([])
    Some(look) -> {
      use simulated <- result.try(seen(state, look))
      let gave_up =
        list.filter_map(state.told, fn(told) {
          case told.answer {
            NotWritten(_) -> Ok(told.index)
            _ -> Error(Nil)
          }
        })
      case in_order(build, sim.make, sim.budget, gave_up) {
        Error(problems) -> Ok(problems)
        Ok(expected) if expected == simulated -> Ok([])
        Ok(expected) -> Ok([NotAsInOrder(in_order: expected, simulated:)])
      }
    }
  }
}

fn seen(
  state: State,
  look: fn() -> Result(String, Unseen),
) -> Result(String, Stop) {
  look() |> result.map_error(fn(unseen) { #(state, [Unreadable(unseen)]) })
}

/// The end of the same script run in order, without faults, skipping the
/// inputs given and every person's retry or skip.
fn in_order(
  build: fn(Backend) -> Scenario(origin),
  make: fn(memory.Clock) -> Backend,
  budget: Int,
  skipping: List(Int),
) -> Result(String, List(Problem)) {
  let #(sim, state) = begin(build, make, no_faults(), budget)
  let ran = {
    use state <- result.try(
      list.index_map(sim.scenario.script, fn(_, index) { index })
      |> list.filter(fn(index) {
        sim.inputs > 0 && !list.contains(skipping, index)
      })
      |> list.try_fold(state, fn(state, index) {
        case dict.get(sim.script, index) {
          Ok(RetryParked) | Ok(SkipParked(..)) -> Ok(state)
          _ -> {
            let #(state, problems) = act(sim, state, Input(index, False, None))
            use <- bool.guard(problems != [], Error(#(state, problems)))
            drain(sim, state)
          }
        }
      }),
    )
    let state = State(..state, next: sim.inputs)
    use state <- result.try(settle_rounds(sim, state, 0))
    case sim.scenario.same {
      Some(look) -> seen(state, look)
      None -> Ok("")
    }
  }
  finish(sim)
  result.map_error(ran, fn(stop) { stop.1 })
}

// The generator: a 64-bit linear congruential one, all in integers, so
// it gives the same numbers on every run.

type Random {
  Random(state: Int)
}

fn random(seed: Int) -> Random {
  next(Random(int.bitwise_exclusive_or(seed, 0x5DEECE66D)))
}

fn next(random: Random) -> Random {
  Random(int.bitwise_and(
    random.state * 6_364_136_223_846_793_005 + 1_442_695_040_888_963_407,
    0xFFFFFFFFFFFFFFFF,
  ))
}

/// A number from 0 to `n` - 1.
fn below(random: Random, n: Int) -> #(Int, Random) {
  let random = next(random)
  #(int.bitwise_shift_right(random.state, 33) % int.max(n, 1), random)
}

fn pick(random: Random, from: List(a)) -> #(a, Random) {
  let #(index, random) = below(random, list.length(from))
  let assert Ok(one) = list.drop(from, index) |> list.first
    as "picked from an empty list"
  #(one, random)
}

fn weighted(random: Random, from: List(#(Int, a))) -> #(a, Random) {
  let total = list.fold(from, 0, fn(total, one) { total + one.0 })
  let #(roll, random) = below(random, total)
  let assert Ok(one) =
    list.fold_until(from, #(roll, Error(Nil)), fn(acc, one) {
      case acc.0 < one.0 {
        True -> list.Stop(#(0, Ok(one.1)))
        False -> list.Continue(#(acc.0 - one.0, Error(Nil)))
      }
    }).1
    as "weighted from an empty list"
  #(one, random)
}

// Foreign functions.

@external(erlang, "shire_ffi", "term_cell")
fn new_cell(value: a) -> Cell(a)

@external(erlang, "shire_ffi", "term_get")
fn cell_get(cell: Cell(a)) -> a

@external(erlang, "shire_ffi", "term_set")
fn cell_set(cell: Cell(a), value: a) -> Nil

@external(erlang, "shire_ffi", "term_drop")
fn cell_drop(cell: Cell(a)) -> Nil
