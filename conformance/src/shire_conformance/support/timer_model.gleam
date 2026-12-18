//// A model check of a workflow's timers, on any backend: random
//// sequences of commands (waits, the identical wait declared again, keeps
//// in the same state or a new one, rests, refusals), each answered now or
//// at rest; firings of deadlines due, whose rules declare the identical
//// wait again, keep, or move; facts heard; and the clock moving on; all
//// against a reference model a few lines long. After every step: the
//// timers armed are the deadlines declared, less those that fired; the
//// deadlines due are exactly those offered to fire, so none is skipped and
//// none fires twice for one declaration; the run rests exactly when
//// nothing is armed, and owes nothing while it rests; each command is
//// answered when its rules say; and the state is the one the rules moved
//// to.
////
//// Faults come among the steps, and each leaves the run exactly where the
//// same history without it would:
////
//// - an answer lost: a command sent before, under any earlier id, sent
////   again. It answers what it answered, or `Owed` while it is owed, and
////   changes nothing: no timer armed or disarmed, the state the same.
//// - the rules crashing once inside a turn, in `decide`, `fire` or
////   `react`. A crashed command writes nothing, and sent again under its id
////   it applies as if first sent. A crashed firing or delivery does not
////   settle: it is held back until the clock passes the minute it crashed
////   in (the system's pauses are shorter than a minute, and `check` never
////   parks), then offered again, and the deadline fires, or the fact is
////   heard, exactly once.
//// - work performed twice: a firing or a delivery that settled, or a
////   firing whose deadline was declared again at another instant or
////   dropped, performed again from its old value, by this system or the
////   one started before it on the same backend, as a driver that lost its
////   acknowledgement would. It is `Stale`, and nothing fires twice for one
////   declaration and nothing is heard twice.
//// - a restart: the plan started afresh on the same backend, and the
////   steps after it run through the new system. Everything committed
////   carries over; the work the system before it claimed is offered again
////   once its claim lapses, when the clock passes the minute it was
////   claimed.
//// - the clock set back a few minutes, as on a host whose clock is
////   corrected, or a copy started on a host with an earlier clock. Every
////   instant the library compares is read on the backend's clock: a
////   deadline is due, a pause over and a claim lapsed when that clock
////   reaches their instant, whatever it did before. So while the clock is
////   back nothing fires that is not due by it, and a firing performed by a
////   driver that saw it due before is `Stale`; nothing fired fires again;
////   once the clock reaches a deadline again it fires, once. A pause or a
////   claim taken before the step lasts until the clock passes its end
////   again: one lease by the clock, but longer than a lease by as much as
////   the clock went back.
////
//// `check_parking` runs the same steps on a system that parks work after
//// two crashes, with a person's retry and skip among the steps; there,
//// rules that crashed on a firing or a delivery crash again on every try
//// of it until a person retries it. A firing or a delivery whose rules
//// crash twice since it was armed, heard or retried is parked: it is
//// listed parked, in the order parked; it is not offered; performed by a
//// driver that holds it, it is `Stale`. A retry offers it again at once,
//// and it fires, or is heard, once. A skip spends a firing without its
//// rules (the state stays where it was), or passes a fact unheard. A
//// parked firing whose deadline a move drops or declares at another
//// instant leaves the parked list in that move: its instance never fires.
//// A person's retry or skip of work that is not parked where they saw it
//// (a firing whose deadline was dropped or moved since, work already
//// fired, heard, retried or skipped) answers `NotParked` and changes
//// nothing: nothing fires, is heard or is spent for it, no skip is
//// recorded, and nothing is listed parked. One behaviour is pinned as the
//// library has it today, so that changing it is a conscious choice: a
//// skip of the run's last armed deadline leaves the answers it owes owed
//// with nothing armed, until its next move, and the reconciliation lists
//// each owed, by the run's partition and its id, and finds no violation.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire.{type Answer, Applied, Crashed, NotWritten, Owed, Refused}
import shire/backend.{type Backend}
import shire/contract.{type Codec, Codec, DecodeError}
import shire/memory
import shire/system.{
  type StateMachine, type System, Parked, Retrying, Settled, Stale,
}
import shire/work.{type Work, Deliver, Fire}
import shire/workflow.{
  type Answering, type Next, AnswerAtRest, AnswerNow, Keep, Rest, Wait,
}
import shire_conformance/rig.{type Rig}
import shire_conformance/support/codecs
import shire_conformance/support/listing
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/random.{type Random, Random, next, pick}

/// Steps per seed.
pub const length = 60

/// The deadlines there are, each its own timer.
const waits = 3

// The workflow.

pub type State {
  /// How many moves the rules made, and the deadlines they last declared,
  /// each a wait and its minute.
  State(moves: Int, declared: List(#(Int, Int)))
}

pub type Command {
  /// Wait on these deadlines, each a wait and its minute, in a new state.
  Go(waits: List(#(Int, Int)), now: Bool)
  /// Declare the same wait again, in a new state.
  Again(now: Bool)
  /// Declare the same wait again, the identical one, in the same state.
  Same(now: Bool)
  /// Keep, in the same state.
  Hold(now: Bool)
  /// Keep, in a new state.
  Mark(now: Bool)
  /// Rest, in a new state.
  Finish(now: Bool)
  Reject
}

pub type Timer {
  Timeout(wait: Int)
}

fn minute(n: Int) -> Timestamp {
  timestamp.add(timestamp.from_unix_seconds(1_000_000), duration.minutes(n))
}

fn timers() -> Codec(Timer) {
  Codec(
    encode: fn(timer: Timer) { "w" <> int.to_string(timer.wait) },
    decode: fn(text) {
      case text {
        "w" <> n ->
          case int.parse(n) {
            Ok(n) -> Ok(Timeout(n))
            Error(Nil) -> Error(DecodeError("not a timer: " <> text))
          }
        _ -> Error(DecodeError("not a timer: " <> text))
      }
    },
  )
}

/// Wait on the deadlines the state names, if any, else rest.
fn restated(state: State, effects) -> Next(State, Timer) {
  case state.declared {
    [] -> Rest(state, effects)
    [#(wait, at), ..rest] ->
      Wait(
        state,
        until: list.fold(
          rest,
          workflow.deadline(at: minute(at), fires: Timeout(wait)),
          fn(set, one) {
            workflow.also(set, at: minute(one.1), fires: Timeout(one.0))
          },
        ),
        effects:,
      )
  }
}

fn answering(now: Bool, next: Next(State, Timer)) -> Answering(State, Timer) {
  case now {
    True -> AnswerNow(next)
    False -> AnswerAtRest(next)
  }
}

fn decide(
  state: State,
  _at: Timestamp,
  command: Command,
) -> Result(Answering(State, Timer), Nil) {
  let moved = State(..state, moves: state.moves + 1)
  case command {
    Go(waits:, now:) ->
      Ok(answering(now, restated(State(state.moves + 1, waits), [])))
    Again(now:) -> Ok(answering(now, restated(moved, [])))
    Same(now:) -> Ok(answering(now, restated(state, [])))
    Hold(now:) -> Ok(answering(now, Keep(state, [])))
    Mark(now:) -> Ok(answering(now, Keep(moved, [])))
    Finish(now:) -> Ok(answering(now, Rest(moved, [])))
    Reject -> Error(Nil)
  }
}

/// A deadline that fires: the identical wait declared again, in the same
/// state, after a number of moves a multiple of four; a keep in the same
/// state after one more, in a new state after two more; the same wait in
/// a new state after three more.
fn fire(
  state: State,
  _at: Timestamp,
  _timer: Timer,
) -> Result(Next(State, Timer), String) {
  let moved = State(..state, moves: state.moves + 1)
  Ok(case state.moves % 4 {
    0 -> restated(state, [])
    1 -> Keep(state, [])
    2 -> Keep(moved, [])
    _ -> restated(moved, [])
  })
}

/// What is heard declares again the deadlines the state names, in a new
/// state.
fn react(
  state: State,
  _at: Timestamp,
  _heard: Nil,
) -> Result(Next(State, Timer), String) {
  Ok(restated(State(..state, moves: state.moves + 1), []))
}

fn topic() -> contract.Topic(Nil) {
  contract.topic(of: contract.name("bell"), kind: "rang", codec: codecs.term())
}

// The switch that crashes the rules.

/// A cell the rules consult, one per seed: set to a rule, that rule
/// crashes the next time it runs, once. Shared by every process, as a
/// backend may run the rules outside the process that sent the command or
/// performed the work.
type Switch

/// The rules the switch crashes.
const deciding = 1

const firing = 2

const hearing = 3

fn switch() -> Switch {
  atomics_new(1, [])
}

fn set(switch: Switch, rule: Int) -> Nil {
  let _ = atomics_put(switch, 1, rule)
  Nil
}

/// Whether the rule the switch was set to has crashed since.
fn tripped(switch: Switch) -> Bool {
  atomics_get(switch, 1) == 0
}

/// Crash, once, if the switch is set to `rule`.
fn trip(switch: Switch, rule: Int) -> Nil {
  case atomics_get(switch, 1) == rule {
    True -> {
      set(switch, 0)
      panic as "the rules crash, as the switch says"
    }
    False -> Nil
  }
}

@external(erlang, "atomics", "new")
fn atomics_new(arity: Int, options: List(Nil)) -> Switch

@external(erlang, "atomics", "get")
fn atomics_get(switch: Switch, index: Int) -> Int

@external(erlang, "atomics", "put")
fn atomics_put(switch: Switch, index: Int, value: Int) -> Dynamic

// The system.

type World {
  World(
    rig: Rig,
    backend: Backend,
    clock: memory.Clock,
    switch: Switch,
    mode: Mode,
    system: System(Origin),
    /// The systems started before this one on the same backend, the
    /// latest first.
    former: List(System(Origin)),
    run: StateMachine(State, Command, Timer, State, Nil, Origin),
    bell: StateMachine(Nil, Nil, shire.NoTimer, Nil, Nil, Origin),
  )
}

/// Whether work that keeps failing is parked for a person.
type Mode {
  /// Never parked: tried until it settles.
  Unparked
  /// Parked after two crashes, among a person's retries and skips; rules
  /// that crashed on a piece of work crash on it until it is retried.
  Parking
}

fn world(rig: Rig, mode: Mode) -> World {
  let clock = memory.clock(at: minute(0))
  started(rig, rig.backend(rig, clock), clock, switch(), mode, [])
}

/// The plan started on `backend`, its rules consulting `switch`.
fn started(
  rig: Rig,
  backend: Backend,
  clock: memory.Clock,
  switch: Switch,
  mode: Mode,
  former: List(System(Origin)),
) -> World {
  let run =
    shire.state_machine(
      named: contract.name("run"),
      storage: rig.storage(rig, fn(_) { State(0, []) }),
      evolve: workflow.evolve,
    )
    |> shire.accepts_answering(
      contract.inbox(
        of: contract.name("run"),
        commands: codecs.term(),
        key: fn(_) { contract.partition("p") },
      )
        |> contract.answering(with: codecs.term()),
      decide: workflow.deciding(fn(state, at, command) {
        trip(switch, deciding)
        decide(state, at, command)
      }),
      answer: fn(_command, state: State, _changes) { state },
    )
    |> shire.hears(
      [
        shire.on_fact(topic(), from: shire.FromBeginning, as_heard: fn(_) {
          [#(contract.partition("p"), Nil)]
        }),
      ],
      react: workflow.reacting(fn(state, at, heard) {
        trip(switch, hearing)
        react(state, at, heard)
      }),
    )
    |> shire.timers(
      codec: timers(),
      fire: workflow.reacting(fn(state, at, timer) {
        trip(switch, firing)
        fire(state, at, timer)
      }),
    )
  let bell =
    shire.state_machine(
      named: contract.name("bell"),
      storage: rig.storage(rig, fn(_) { Nil }),
      evolve: shire.keeps_nothing,
    )
    |> shire.accepts(
      contract.inbox(
        of: contract.name("bell"),
        commands: codecs.term(),
        key: fn(_) { contract.partition("b") },
      ),
      decide: fn(_, _, _) {
        shire.Accept([Nil], [shire.announce(topic(), Nil)])
      },
    )
  let #(plan, run_handle) =
    system.plan(origins: origin.codec()) |> system.add(run)
  let #(plan, bell_handle) = system.add(plan, bell)
  let assert Ok(started) =
    system.start_with(plan, on: backend, options: options(mode))
  let assert Ok(run) = system.get(started, run_handle)
  let assert Ok(bell) = system.get(started, bell_handle)
  World(
    rig:,
    backend:,
    clock:,
    switch:,
    mode:,
    system: started,
    former:,
    run:,
    bell:,
  )
}

/// Work that does not settle is tried again within half a minute, so a
/// crashed firing or delivery waits until the clock passes the minute it
/// crashed in, as the model has it; it is parked after `attempts` crashes.
fn options(mode: Mode) -> system.Options {
  system.Options(
    ..system.defaults(),
    max_attempts: attempts(mode),
    longest_pause: duration.seconds(30),
  )
}

/// Whether the rules of work so standing crash on its next try whatever
/// the step: once they crashed, until a person retries it, when parking.
fn keeps_crashing(mode: Mode, offer: Offer) -> Bool {
  mode == Parking && offer.crashes > 0
}

/// How many crashes park a piece of work.
fn attempts(mode: Mode) -> Int {
  case mode {
    Unparked -> 1_000_000
    Parking -> 2
  }
}

// The model.

/// A deadline as the model keeps it: its minute; whether it is armed or
/// fired; which arming of its timer it is; and how its firing stands to be
/// offered.
type Kept {
  Kept(at: Int, armed: Bool, instance: Int, offer: Offer)
}

/// How a piece of work stands to be offered, by the clock in minutes: held
/// back while the clock is at or before the minute `held` (a pause after a
/// crash, or the claim of a system started before, each over within a
/// minute of when it began); claimed by the system now running at the
/// minute `claim`; how many times its rules crashed since it was armed,
/// heard or retried; and whether it is parked.
type Offer {
  Offer(held: Option(Int), claim: Option(Int), crashes: Int, parked: Bool)
}

const fresh = Offer(held: None, claim: None, crashes: 0, parked: False)

/// Whether work so standing is not offered at `now`: parked, or held back.
fn withheld(offer: Offer, now: Int) -> Bool {
  offer.parked
  || case offer.held {
    Some(until) -> now <= until
    None -> False
  }
}

/// Work so standing, offered at `now` to the system running: claimed then,
/// unless its own claim still runs, as a claim is never extended. The
/// claim takes the place of what held it back before, the end of a pause
/// or of another's claim, even once the clock goes back before that end.
fn claimed(offer: Offer, now: Int) -> Offer {
  case offer.claim {
    Some(at) if now <= at -> Offer(..offer, held: None)
    _ -> Offer(..offer, held: None, claim: Some(now))
  }
}

/// Work so standing once the system that claimed it is replaced: held back
/// until its claim lapses.
fn lapsing(offer: Offer) -> Offer {
  let held = case offer.held, offer.claim {
    Some(held), Some(claim) -> Some(int.max(held, claim))
    None, claim -> claim
    held, None -> held
  }
  Offer(..offer, held:, claim: None)
}

/// Work so standing after its rules crashed at `now`: paused until the
/// clock passes `now`, or parked at the crash that makes `attempts`.
fn after_crash(offer: Offer, now: Int, attempts: Int) -> Offer {
  let crashes = offer.crashes + 1
  case crashes >= attempts {
    True -> Offer(held: None, claim: None, crashes:, parked: True)
    False -> Offer(held: Some(now), claim: None, crashes:, parked: False)
  }
}

/// What a command sent under an id came to.
type Record {
  /// Answered: sent again, it answers the same.
  Answered(Answer(State, Nil))
  /// Owed until the run rests.
  Owing
  /// Nothing was written, as its rules crashed: sent again, it applies.
  Lost
}

type Model {
  Model(
    state: State,
    /// Each deadline declared, by its wait.
    deadlines: Dict(Int, Kept),
    /// The ids of the commands owed, in the order owed.
    owed: List(String),
    /// The clock, in minutes.
    now: Int,
    /// How many times a timer was armed.
    armings: Int,
    /// The facts rung and not yet heard.
    unheard: Int,
    /// How the delivery of the first of them stands to be offered.
    hearing: Offer,
    /// Each firing parked, its wait and the arming of its deadline, in the
    /// order parked.
    parked: List(#(Int, Int)),
    /// Each firing parked whose deadline a move dropped or declared at
    /// another instant since, which a person has not yet tried to act on.
    gone: List(#(Int, Int)),
    /// Whether a person's skip of the last deadline armed left answers
    /// owed with nothing armed, until the run next moves.
    stranded: Bool,
    /// Each command sent, by its id, and what it came to.
    sent: Dict(String, #(Command, Record)),
    /// The ids sent, in the order first sent.
    ids: List(String),
  )
}

fn start() -> Model {
  Model(
    state: State(0, []),
    deadlines: dict.new(),
    owed: [],
    now: 0,
    armings: 0,
    unheard: 0,
    hearing: fresh,
    parked: [],
    gone: [],
    stranded: False,
    sent: dict.new(),
    ids: [],
  )
}

/// Where a move leaves the deadlines: a wait keeps each it declares at the
/// minute it has, armed or fired, arms each new or moved, and forgets the
/// others; a rest forgets them all; a keep leaves them. And how many times
/// a timer was armed after it.
fn moved(
  deadlines: Dict(Int, Kept),
  armings: Int,
  next: Next(State, Timer),
) -> #(Dict(Int, Kept), Int) {
  case next {
    Rest(..) -> #(dict.new(), armings)
    Keep(..) -> #(deadlines, armings)
    Wait(until:, ..) -> {
      let #(armings, kept) =
        workflow.deadlines(until)
        |> list.map_fold(armings, fn(armings, one) {
          let wait = one.fires.wait
          let at = minute_of(one.at)
          case dict.get(deadlines, wait) {
            Ok(kept) if kept.at == at -> #(armings, #(wait, kept))
            _ -> #(
              armings + 1,
              #(
                wait,
                Kept(at:, armed: True, instance: armings + 1, offer: fresh),
              ),
            )
          }
        })
      #(dict.from_list(kept), armings)
    }
  }
}

fn minute_of(at: Timestamp) -> Int {
  let #(seconds, _) = timestamp.to_unix_seconds_and_nanoseconds(at)
  { seconds - 1_000_000 } / 60
}

fn armed_in(model: Model) -> List(#(Int, Int)) {
  dict.to_list(model.deadlines)
  |> list.filter(fn(one) { { one.1 }.armed })
  |> list.map(fn(one) { #(one.0, { one.1 }.at) })
  |> list.sort(compare)
}

/// The deadlines due and not held back or parked: those offered to fire.
fn due_in(model: Model) -> List(#(Int, Int)) {
  dict.to_list(model.deadlines)
  |> list.filter(fn(one) { offered_at(one.1, model.now) })
  |> list.map(fn(one) { #(one.0, { one.1 }.at) })
  |> list.sort(compare)
}

fn offered_at(kept: Kept, now: Int) -> Bool {
  kept.armed && kept.at <= now && !withheld(kept.offer, now)
}

fn compare(a: #(Int, Int), b: #(Int, Int)) {
  int.compare(a.0, b.0) |> order.break_tie(int.compare(a.1, b.1))
}

/// The model after a move: the state, the deadlines, the firings parked
/// whose deadline it dropped or moved gone from the parked, and, if nothing
/// is armed after it, nothing owed, each answer owed answered with the
/// state it rests in.
fn after(model: Model, next: Next(State, Timer)) -> Model {
  let #(deadlines, armings) = moved(model.deadlines, model.armings, next)
  let #(parked, gone) =
    list.partition(model.parked, fn(one) {
      case dict.get(deadlines, one.0) {
        Ok(kept) -> kept.instance == one.1 && kept.armed
        Error(Nil) -> False
      }
    })
  let model =
    Model(
      ..model,
      state: next.state,
      deadlines:,
      armings:,
      stranded: False,
      parked:,
      gone: list.append(model.gone, gone),
    )
  case armed_in(model) {
    [] -> {
      let sent =
        list.fold(model.owed, model.sent, fn(sent, id) {
          let assert Ok(#(command, _)) = dict.get(sent, id)
          dict.insert(sent, id, #(command, Answered(Applied(model.state))))
        })
      Model(..model, owed: [], sent:)
    }
    _ -> model
  }
}

fn recorded(model: Model, id: String, command: Command, record: Record) {
  let ids = case dict.has_key(model.sent, id) {
    True -> model.ids
    False -> list.append(model.ids, [id])
  }
  Model(..model, sent: dict.insert(model.sent, id, #(command, record)), ids:)
}

// The steps.

type Input {
  Send(Command)
  /// Fire the one of the deadlines due at this index, if any is.
  FireDue(index: Int)
  Ring
  Advance(minutes: Int)
  /// Send again the command sent under the id at this index, its answer
  /// lost.
  Resend(index: Int)
  /// A send, a firing or a ring whose rules crash once.
  Crashing(Input)
  /// Perform again the work at this index of the work spent.
  Replay(index: Int)
  /// Start the plan again on the same backend.
  Restart
  /// Set the clock back this many minutes.
  Back(minutes: Int)
  /// A person retries the work parked at this index, if any is.
  Retry(index: Int)
  /// A person skips the work parked at this index, if any is.
  Skip(index: Int)
}

fn generate(random: Random, model: Model, mode: Mode) -> #(Input, Random) {
  let aside = model.parked != [] || model.hearing.parked || model.gone != []
  let retrying =
    list.any(dict.values(model.deadlines), fn(kept) {
      kept.armed && keeps_crashing(mode, kept.offer) && !kept.offer.parked
    })
  case mode {
    Unparked -> generated(random, model.now)
    Parking -> {
      // When parking, a person acts on parked work soon, and the clock
      // soon moves on to the next try of a firing that keeps crashing.
      let #(soon, random) = next(random, 4)
      case soon, aside, retrying {
        0, True, _ -> by_a_person(random)
        1, _, True -> #(Advance(1), random)
        _, _, _ -> generated(random, model.now)
      }
    }
  }
}

/// A person's retry or skip of the work parked at a random index.
fn by_a_person(random: Random) -> #(Input, Random) {
  let #(skips, random) = next(random, 2)
  let #(index, random) = next(random, 1000)
  case skips {
    0 -> #(Retry(index), random)
    _ -> #(Skip(index), random)
  }
}

fn generated(random: Random, now: Int) -> #(Input, Random) {
  let #(kind, random) = next(random, 20)
  case kind {
    13 | 14 -> {
      let #(index, random) = next(random, 1000)
      #(Resend(index), random)
    }
    15 | 16 -> {
      let #(rule, random) = next(random, 4)
      case rule {
        0 -> {
          let #(kind, random) = next(random, 8)
          let #(input, random) = ordinary(random, kind, now)
          #(Crashing(input), random)
        }
        1 | 2 -> {
          let #(wait, random) = next(random, waits)
          #(Crashing(FireDue(wait)), random)
        }
        _ -> #(Crashing(Ring), random)
      }
    }
    17 -> {
      let #(index, random) = next(random, 1000)
      #(Replay(index), random)
    }
    18 -> #(Restart, random)
    19 -> rarer(random)
    _ -> ordinary(random, kind, now)
  }
}

/// A rarer step: the clock set back one to three minutes, or moved on one
/// or two, so that it passes again what it went back over.
fn rarer(random: Random) -> #(Input, Random) {
  let #(back, random) = next(random, 3)
  let #(by, random) = next(random, 3)
  case back {
    0 -> #(Back(by + 1), random)
    _ -> #(Advance(by % 2 + 1), random)
  }
}

/// A step with no fault, of `kind` below 13: a send below 8.
fn ordinary(random: Random, kind: Int, now: Int) -> #(Input, Random) {
  let #(wait, random) = next(random, waits)
  let #(answer_now, random) = next(random, 2)
  let answer_now = answer_now == 0
  case kind {
    0 | 1 -> {
      // From a minute ago, due at once, to two minutes on.
      let #(at, random) = next(random, 4)
      let #(more, random) = next(random, 2)
      let #(other, random) = next(random, waits)
      let #(other_at, random) = next(random, 4)
      let waits = case more {
        0 -> [#(wait, now + at - 1)]
        _ -> [#(wait, now + at - 1), #(other, now + other_at - 1)]
      }
      #(Send(Go(waits, answer_now)), random)
    }
    2 -> #(Send(Again(answer_now)), random)
    3 -> #(Send(Same(answer_now)), random)
    4 -> #(Send(Hold(answer_now)), random)
    5 -> #(Send(Mark(answer_now)), random)
    6 -> #(Send(Finish(answer_now)), random)
    7 -> #(Send(Reject), random)
    8 | 9 | 10 -> #(FireDue(wait), random)
    11 -> #(Ring, random)
    _ -> #(Advance(wait), random)
  }
}

/// What the check saw of the work, to perform it again: each firing
/// offered, with the wait and the arming of its deadline, and each
/// delivery that settled.
type Trail {
  Trail(firings: Dict(Work, #(Int, Int)), deliveries: List(Work))
}

/// One seed's run: `length` random steps, each checked against the model.
pub fn check(rig: Rig, seed: Int) -> Nil {
  checked(rig, seed, Unparked)
}

/// One seed's run on a system that parks work after two crashes, among a
/// person's retries and skips.
pub fn check_parking(rig: Rig, seed: Int) -> Nil {
  checked(rig, seed, Parking)
}

fn checked(rig: Rig, seed: Int, mode: Mode) -> Nil {
  step(world(rig, mode), Random(seed), seed, 0, start(), Trail(dict.new(), []))
}

fn step(
  world: World,
  random: Random,
  seed: Int,
  n: Int,
  model: Model,
  trail: Trail,
) -> Nil {
  case n >= length {
    True -> Nil
    False -> {
      let #(input, random) = generate(random, model, world.mode)
      let where = fn(what) {
        "seed "
        <> int.to_string(seed)
        <> case world.mode {
          Unparked -> ""
          Parking -> " (parking)"
        }
        <> ", step "
        <> int.to_string(n)
        <> ", "
        <> string.inspect(input)
        <> ": "
        <> what
      }
      let id = "c" <> int.to_string(n)
      let #(world, model, trail) = case input {
        Send(command) -> #(world, sent(world, model, id, command, where), trail)
        FireDue(index) -> #(
          world,
          fired(world, model, index, False, where),
          trail,
        )
        Ring -> {
          let #(model, trail) = rang(world, model, n, False, trail, where)
          #(world, model, trail)
        }
        Advance(minutes) -> #(world, advanced(world, model, minutes), trail)
        Resend(index) -> #(world, resent(world, model, index, where), trail)
        Crashing(Send(command)) -> #(
          world,
          crashed(world, model, id, command, where),
          trail,
        )
        Crashing(FireDue(index)) -> #(
          world,
          fired(world, model, index, True, where),
          trail,
        )
        // A ring, the only other step that crashes.
        Crashing(_) -> {
          let #(model, trail) = rang(world, model, n, True, trail, where)
          #(world, model, trail)
        }
        Replay(index) -> #(
          world,
          replayed(world, model, index, trail, where),
          trail,
        )
        Restart -> {
          let #(world, model) = restarted(world, model)
          #(world, model, trail)
        }
        Back(minutes) -> #(world, advanced(world, model, 0 - minutes), trail)
        Retry(index) -> #(
          world,
          retried(world, model, index, trail, where),
          trail,
        )
        Skip(index) -> #(
          world,
          passed_over(world, model, index, trail, where),
          trail,
        )
      }
      set(world.switch, 0)
      let #(model, trail) = agrees(world, model, trail, where)
      step(world, random, seed, n + 1, model, trail)
    }
  }
}

fn sent(
  world: World,
  model: Model,
  id: String,
  command: Command,
  where,
) -> Model {
  let answer = system.send(world.run, contract.id(id), origin.a_test(), command)
  case decide(model.state, minute(model.now), command) {
    Error(Nil) -> {
      assert answer == Refused(Nil) as where("not refused")
      recorded(model, id, command, Answered(answer))
    }
    Ok(answering) -> {
      let after = after(model, answering.next)
      let rests = armed_in(after) == []
      case answering, rests {
        AnswerAtRest(_), False -> {
          assert answer == Owed as where("not owed")
          Model(..after, owed: list.append(model.owed, [id]))
          |> recorded(id, command, Owing)
        }
        _, _ -> {
          assert answer == Applied(after.state)
            as where("not answered: " <> string.inspect(answer))
          recorded(after, id, command, Answered(answer))
        }
      }
    }
  }
}

/// A command whose `decide` crashes: nothing is written.
fn crashed(
  world: World,
  model: Model,
  id: String,
  command: Command,
  where,
) -> Model {
  set(world.switch, deciding)
  let answer = system.send(world.run, contract.id(id), origin.a_test(), command)
  assert tripped(world.switch) as where("the rules did not run")
  let assert NotWritten(Crashed(_)) = answer
    as where("a crashed turn answered " <> string.inspect(answer))
  recorded(model, id, command, Lost)
}

/// A command sent before, sent again under its id.
fn resent(world: World, model: Model, index: Int, where) -> Model {
  case model.ids {
    [] -> model
    ids -> {
      let assert Ok(id) = list.drop(ids, index % list.length(ids)) |> list.first
      let assert Ok(#(command, record)) = dict.get(model.sent, id)
      case record {
        Lost -> sent(world, model, id, command, where)
        Owing -> {
          let answer =
            system.send(world.run, contract.id(id), origin.a_test(), command)
          assert answer == Owed
            as where(id <> " owed, answered " <> string.inspect(answer))
          model
        }
        Answered(before) -> {
          let answer =
            system.send(world.run, contract.id(id), origin.a_test(), command)
          assert answer == before
            as where(
              id
              <> " answered "
              <> string.inspect(before)
              <> ", now "
              <> string.inspect(answer),
            )
          model
        }
      }
    }
  }
}

/// The firings offered, by wait, and the deliveries offered, as the
/// backend lists them.
fn offered(world: World) -> #(List(#(Int, Work)), List(Work)) {
  let pending = listing.pending(world.system)
  let firings =
    list.filter_map(pending, fn(work) {
      case work {
        Fire(timer) ->
          case timers().decode(timer.signal) {
            Ok(Timeout(wait)) -> Ok(#(wait, work))
            Error(_) -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })
  let deliveries =
    list.filter(pending, fn(work) {
      case work {
        Deliver(..) -> True
        _ -> False
      }
    })
  #(firings, deliveries)
}

fn fired(world: World, model: Model, index: Int, crash: Bool, where) -> Model {
  let due = due_in(model)
  let #(offered, _) = offered(world)
  // None skipped, none offered that is not due: exactly the deadlines due.
  assert list.map(offered, fn(one) { one.0 }) |> list.sort(int.compare)
    == list.map(due, fn(one) { one.0 })
    as where(
      "offered " <> string.inspect(offered) <> ", due " <> string.inspect(due),
    )
  case due {
    [] -> model
    _ -> {
      // When parking, a deadline whose rules crashed is tried first.
      let crashed =
        list.filter(due, fn(one) {
          case dict.get(model.deadlines, one.0) {
            Ok(kept) -> keeps_crashing(world.mode, kept.offer)
            Error(Nil) -> False
          }
        })
      let #(#(wait, _), _) = case crashed {
        [] -> pick(Random(index + 7), due)
        _ -> pick(Random(index + 7), crashed)
      }
      let assert Ok(work) = list.key_find(offered, wait)
      let assert Ok(kept) = dict.get(model.deadlines, wait)
      case crash || keeps_crashing(world.mode, kept.offer) {
        True -> {
          set(world.switch, firing)
          let done = listing.perform(world.system, work)
          assert tripped(world.switch) as where("the rules did not run")
          let offer = after_crash(kept.offer, model.now, attempts(world.mode))
          let model =
            Model(
              ..model,
              deadlines: dict.insert(
                model.deadlines,
                wait,
                Kept(..kept, offer:),
              ),
            )
          case offer.parked, done {
            True, Parked(..) ->
              Model(
                ..model,
                parked: list.append(model.parked, [#(wait, kept.instance)]),
              )
            False, Retrying(..) -> model
            _, _ ->
              panic as where("a crashed firing came to " <> string.inspect(done))
          }
        }
        False -> {
          assert listing.perform(world.system, work) == Settled
            as where("the firing did not settle")
          let spent =
            Model(
              ..model,
              deadlines: dict.insert(
                model.deadlines,
                wait,
                Kept(..kept, armed: False),
              ),
            )
          let assert Ok(next) =
            fire(model.state, minute(model.now), Timeout(wait))
          after(spent, next)
        }
      }
    }
  }
}

fn rang(
  world: World,
  model: Model,
  n: Int,
  crash: Bool,
  trail: Trail,
  where,
) -> #(Model, Trail) {
  assert system.send(
      world.bell,
      contract.id("ring" <> int.to_string(n)),
      origin.a_test(),
      Nil,
    )
    == Applied(Nil)
  let model = Model(..model, unheard: model.unheard + 1)
  let crash = crash || keeps_crashing(world.mode, model.hearing)
  case withheld(model.hearing, model.now), crash {
    // Held back or parked: nothing is offered.
    True, _ -> #(model, trail)
    False, True -> {
      set(world.switch, hearing)
      let #(_, deliveries) = offered(world)
      let assert [work] = deliveries
        as where("offered " <> string.inspect(deliveries))
      let done = listing.perform(world.system, work)
      assert tripped(world.switch) as where("the rules did not run")
      let hearing = after_crash(model.hearing, model.now, attempts(world.mode))
      case hearing.parked, done {
        True, Parked(..) | False, Retrying(..) -> Nil
        _, _ ->
          panic as where("a crashed delivery came to " <> string.inspect(done))
      }
      #(Model(..model, hearing:), trail)
    }
    False, False -> heard(world, model, trail, where)
  }
}

/// Every fact rung and not yet heard, heard, each in a delivery of its
/// own.
fn heard(world: World, model: Model, trail: Trail, where) -> #(Model, Trail) {
  case model.unheard {
    0 -> #(model, trail)
    _ -> {
      let #(_, deliveries) = offered(world)
      let assert [work] = deliveries
        as where("offered " <> string.inspect(deliveries))
      assert listing.perform(world.system, work) == Settled
        as where("a delivery did not settle")
      let assert Ok(next) = react(model.state, minute(model.now), Nil)
      let model =
        after(Model(..model, unheard: model.unheard - 1, hearing: fresh), next)
      heard(
        world,
        model,
        Trail(..trail, deliveries: [work, ..trail.deliveries]),
        where,
      )
    }
  }
}

/// The clock moves on, or back: what is held back stays held until the
/// clock passes the minute it is held to.
fn advanced(world: World, model: Model, minutes: Int) -> Model {
  memory.set(world.clock, to: minute(model.now + minutes))
  Model(..model, now: model.now + minutes)
}

/// Work not to be performed now, performed: a firing that fired, or whose
/// deadline was declared at another instant or dropped; a firing parked,
/// or not due by the clock, as it is once the clock went back; or a
/// delivery that settled.
fn replayed(
  world: World,
  model: Model,
  index: Int,
  trail: Trail,
  where,
) -> Model {
  let firings =
    dict.to_list(trail.firings)
    |> list.filter_map(fn(one) {
      let #(work, #(wait, instance)) = one
      case dict.get(model.deadlines, wait) {
        Ok(kept)
          if kept.instance == instance
          && kept.armed
          && !kept.offer.parked
          && kept.at <= model.now
        -> Error(Nil)
        _ -> Ok(work)
      }
    })
  case list.append(firings, trail.deliveries) {
    [] -> model
    spent -> {
      let assert Ok(work) =
        list.drop(spent, index % list.length(spent)) |> list.first
      // By a driver of the system started before, if there was one.
      let by = case world.former, index % 2 {
        [former, ..], 0 -> former
        _, _ -> world.system
      }
      let done = system.perform(by, work)
      assert done == Stale
        as where(
          "performed again, "
          <> string.inspect(work)
          <> " came to "
          <> string.inspect(done),
        )
      model
    }
  }
}

/// The plan started again on the same backend. What the system before it
/// claimed is held back until its claim lapses.
fn restarted(world: World, model: Model) -> #(World, Model) {
  let world =
    started(world.rig, world.backend, world.clock, world.switch, world.mode, [
      world.system,
      ..world.former
    ])
  let deadlines =
    dict.map_values(model.deadlines, fn(_, kept) {
      Kept(..kept, offer: lapsing(kept.offer))
    })
  #(world, Model(..model, deadlines:, hearing: lapsing(model.hearing)))
}

/// The work a person acts on, chosen by `index`: most often work listed
/// parked, if any is; otherwise work they saw before that is not parked
/// (`Unlisted`): a firing parked whose deadline was dropped or moved since,
/// or any firing offered or delivery settled before.
type Acted {
  Listed(Work)
  Unlisted(Work)
}

fn acted_on(
  world: World,
  model: Model,
  index: Int,
  trail: Trail,
) -> Result(Acted, Nil) {
  let parked = list.map(listing.parked(world.system), fn(one) { one.work })
  let gone = list.filter_map(model.gone, fn(one) { work_of(trail, one) })
  let seen =
    list.append(
      dict.keys(trail.firings) |> list.sort(compare_works),
      trail.deliveries,
    )
    |> list.filter(fn(work) {
      !list.contains(parked, work) && !list.contains(gone, work)
    })
  let stale = list.append(gone, seen)
  case parked, stale, index % 4 {
    [], [], _ -> Error(Nil)
    [_, ..], _, 1 | [_, ..], _, 2 | [_, ..], _, 3 | [_, ..], [], _ ->
      Ok(Listed(nth(parked, index / 4)))
    _, _, _ ->
      // The firings gone first, so that each is acted on soon.
      case gone {
        [first, ..] -> Ok(Unlisted(first))
        [] -> Ok(Unlisted(nth(stale, index / 4)))
      }
  }
}

fn nth(works: List(Work), index: Int) -> Work {
  let assert Ok(work) =
    list.drop(works, index % list.length(works)) |> list.first
  work
}

fn compare_works(a: Work, b: Work) -> order.Order {
  string.compare(string.inspect(a), string.inspect(b))
}

/// The firing the trail saw for a deadline's arming.
fn work_of(trail: Trail, arming: #(Int, Int)) -> Result(Work, Nil) {
  dict.to_list(trail.firings)
  |> list.find(fn(one) { one.1 == arming })
  |> result.map(fn(one) { one.0 })
}

/// A person's act on work that is not parked: it answers `NotParked`, and
/// changes nothing; a firing gone is no longer waiting for an act.
fn not_parked(
  model: Model,
  work: Work,
  done: Result(Nil, system.AsideError),
  trail: Trail,
  where,
) -> Model {
  assert done == Error(system.NotParked(work))
    as where(
      "an act on "
      <> string.inspect(work)
      <> " came to "
      <> string.inspect(done),
    )
  case dict.get(trail.firings, work) {
    Ok(arming) ->
      Model(..model, gone: list.filter(model.gone, fn(one) { one != arming }))
    Error(Nil) -> model
  }
}

/// A person's retry of parked work: offered again at once, its crashes
/// counted afresh.
fn retried(
  world: World,
  model: Model,
  index: Int,
  trail: Trail,
  where,
) -> Model {
  case acted_on(world, model, index, trail) {
    Error(Nil) -> model
    Ok(Unlisted(work)) ->
      not_parked(model, work, system.retry(world.system, work), trail, where)
    Ok(Listed(work)) -> {
      assert system.retry(world.system, work) == Ok(Nil)
        as where("not retried: " <> string.inspect(work))
      case work {
        Fire(_) -> {
          let assert Ok(#(wait, instance)) = dict.get(trail.firings, work)
          let assert Ok(kept) = dict.get(model.deadlines, wait)
          assert kept.instance == instance && kept.armed
            as where("a firing listed parked is not the deadline armed")
          Model(
            ..model,
            parked: list.filter(model.parked, fn(one) { one.1 != instance }),
            deadlines: dict.insert(
              model.deadlines,
              wait,
              Kept(..kept, offer: fresh),
            ),
          )
        }
        _ -> Model(..model, hearing: fresh)
      }
    }
  }
}

/// A person's skip of parked work: a firing spent, its rules never run, or
/// a fact passed over unheard.
fn passed_over(
  world: World,
  model: Model,
  index: Int,
  trail: Trail,
  where,
) -> Model {
  case acted_on(world, model, index, trail) {
    Error(Nil) -> model
    Ok(Unlisted(work)) ->
      not_parked(
        model,
        work,
        system.skip(world.system, work, by: "a person", because: "late"),
        trail,
        where,
      )
    Ok(Listed(work)) -> {
      assert system.skip(world.system, work, by: "a person", because: "crashes")
        == Ok(Nil)
        as where("not skipped: " <> string.inspect(work))
      case work {
        Fire(_) -> {
          let assert Ok(#(wait, instance)) = dict.get(trail.firings, work)
          let assert Ok(kept) = dict.get(model.deadlines, wait)
          assert kept.instance == instance && kept.armed
            as where("a firing listed parked is not the deadline armed")
          let model =
            Model(
              ..model,
              parked: list.filter(model.parked, fn(one) { one.1 != instance }),
              deadlines: dict.insert(
                model.deadlines,
                wait,
                Kept(..kept, armed: False, offer: fresh),
              ),
            )
          case armed_in(model), model.owed {
            [], [_, ..] ->
              reported(world, Model(..model, stranded: True), work, where)
            _, _ -> model
          }
        }
        _ -> Model(..model, unheard: model.unheard - 1, hearing: fresh)
      }
    }
  }
}

/// What the reconciliation says once a skip of the run's last deadline
/// left answers owed with nothing armed: no violation; the skip, by whom;
/// and each answer owed, by the run's partition, under its id, to a direct
/// caller, in the order owed: what a person needs to move the run on.
fn reported(world: World, model: Model, work: Work, where) -> Model {
  let assert Ok(report) = system.reconcile(world.system, duration.hours(24), [])
  assert report.violations == []
    as where("violations: " <> string.inspect(report.violations))
  assert list.map(report.owed, fn(one) {
      #(one.state_machine, one.partition, one.id, one.asked)
    })
    == list.map(model.owed, fn(id) {
      #(contract.name("run"), contract.partition("p"), contract.id(id), None)
    })
    as where("reported owed: " <> string.inspect(report.owed))
  assert list.any(report.skipped, fn(one) {
    one.work == work && one.by == "a person"
  })
    as where("the skip not reported: " <> string.inspect(report.skipped))
  model
}

/// The backend agrees with the model. And the model, with the work offered
/// now claimed; and the trail, with the firings offered now.
fn agrees(world: World, model: Model, trail: Trail, where) -> #(Model, Trail) {
  let assert Ok(read) = system.read(world.run, contract.partition("p"))
  let armed =
    list.map(read.armed, fn(one) { #(one.timer.wait, minute_of(one.due)) })
    |> list.sort(compare)
  // The timers armed are the deadlines declared, less those that fired.
  assert armed == armed_in(model)
    as where(
      "armed "
      <> string.inspect(armed)
      <> ", the model has "
      <> string.inspect(armed_in(model)),
    )
  assert read.state == model.state as where("another state")
  // Owed only while it waits, and exactly what the model owes.
  let owed = list.map(read.owed, fn(one) { one.id })
  assert owed == list.map(model.owed, contract.id)
    as where("owes " <> string.inspect(owed))
  // Only a person's skip of the last deadline leaves answers owed with
  // nothing armed (exactly those owed before it), until the next move.
  assert armed != [] || owed == [] || model.stranded as where("owes at rest")
  // Offered to fire: exactly what is due by the model and not held back.
  let #(firings, deliveries) = offered(world)
  assert list.map(firings, fn(one) { one.0 }) |> list.sort(int.compare)
    == list.map(due_in(model), fn(one) { one.0 })
    as where("offered other than due: " <> string.inspect(firings))
  // A delivery offered exactly when a fact is unheard and its delivery not
  // held back or parked.
  let hearing = model.unheard > 0 && !withheld(model.hearing, model.now)
  assert list.length(deliveries)
    == case hearing {
      True -> 1
      False -> 0
    }
    as where("deliveries offered: " <> string.inspect(deliveries))
  // Parked: exactly the firings and the delivery the model parked, the
  // firings in the order parked.
  let #(fires, lines) =
    listing.parked(world.system)
    |> list.partition(fn(one) {
      case one.work {
        Fire(_) -> True
        _ -> False
      }
    })
  let parked =
    list.map(fires, fn(one) {
      dict.get(trail.firings, one.work) |> result.unwrap(#(-1, -1))
    })
  assert parked == model.parked as where("parked " <> string.inspect(fires))
  assert list.length(lines)
    == case model.hearing.parked {
      True -> 1
      False -> 0
    }
    as where("parked " <> string.inspect(lines))
  let model =
    Model(
      ..model,
      deadlines: dict.map_values(model.deadlines, fn(_, kept) {
        case offered_at(kept, model.now) {
          True -> Kept(..kept, offer: claimed(kept.offer, model.now))
          False -> kept
        }
      }),
      hearing: case hearing {
        True -> claimed(model.hearing, model.now)
        False -> model.hearing
      },
    )
  #(
    model,
    Trail(
      ..trail,
      firings: list.fold(firings, trail.firings, fn(seen, one) {
        let assert Ok(kept) = dict.get(model.deadlines, one.0)
        dict.insert(seen, one.1, #(one.0, kept.instance))
      }),
    ),
  )
}
