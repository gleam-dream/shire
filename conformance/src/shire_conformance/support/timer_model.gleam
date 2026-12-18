//// A model check of a workflow's timers, on any backend: random
//// sequences of commands (waits, the identical wait declared again, keeps
//// in the same state or a new one, moves that arm and disarm timers
//// themselves, rests, refusals), each answered now or at rest; firings of
//// deadlines due, whose rules declare the identical wait again, keep, or
//// move; facts heard; and the clock moving on; all against a reference
//// model a few lines long. After every step: the timers armed are the
//// deadlines declared, less those that fired; the deadlines due are
//// exactly those offered to fire, so none is skipped and none fires twice
//// for one declaration; the run rests exactly when nothing is armed, and
//// owes nothing while it rests; each command is answered when its rules
//// say; and the state is the one the rules moved to.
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
////   settle: it is held back until the clock next moves (the system's
////   pauses are shorter than a minute and it never parks), then offered
////   again, and the deadline fires, or the fact is heard, exactly once.
//// - work performed twice: a firing or a delivery that settled, or a
////   firing whose deadline was declared again at another instant or
////   dropped, performed again from its old value, by this system or the
////   one started before it on the same backend, as a driver that lost its
////   acknowledgement would. It is `Stale`, and nothing fires twice for one
////   declaration and nothing is heard twice.
//// - a restart: the plan started afresh on the same backend, and the
////   steps after it run through the new system. Everything committed
////   carries over; the work the system before it claimed is offered again
////   once its claim lapses, when the clock next moves.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/order
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire.{type Answer, Applied, Crashed, NotWritten, Owed, Refused}
import shire/backend.{type Backend}
import shire/contract.{type Codec, Codec, DecodeError}
import shire/memory
import shire/system.{type StateMachine, type System, Retrying, Settled, Stale}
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
  /// Declare the same wait again, disarming and arming its timers itself.
  Meddle(wait: Int, now: Bool)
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
    Meddle(wait:, now:) ->
      Ok(answering(
        now,
        restated(state, [
          shire.disarm(Timeout(wait)),
          shire.arm(at: minute(1000), timer: Timeout(wait)),
        ]),
      ))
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
    system: System(Origin),
    /// The systems started before this one on the same backend, the
    /// latest first.
    former: List(System(Origin)),
    run: StateMachine(State, Command, Timer, State, Nil, Origin),
    bell: StateMachine(Nil, Nil, shire.NoTimer, Nil, Nil, Origin),
  )
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: minute(0))
  started(rig, rig.backend(rig, clock), clock, switch(), [])
}

/// The plan started on `backend`, its rules consulting `switch`.
fn started(
  rig: Rig,
  backend: Backend,
  clock: memory.Clock,
  switch: Switch,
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
    system.start_with(plan, on: backend, options: options())
  let assert Ok(run) = system.get(started, run_handle)
  let assert Ok(bell) = system.get(started, bell_handle)
  World(rig:, backend:, clock:, switch:, system: started, former:, run:, bell:)
}

/// Work that does not settle is tried again within half a minute, and is
/// never parked: a crashed firing or delivery waits until the clock next
/// moves, as the model has it.
fn options() -> system.Options {
  system.Options(
    ..system.defaults(),
    max_attempts: 1_000_000,
    longest_pause: duration.seconds(30),
  )
}

// The model.

/// A deadline as the model keeps it: its minute; whether it is armed or
/// fired; which arming of its timer it is; and whether its firing is held
/// back until the clock next moves, by a crash or a claim of a system
/// started before.
type Kept {
  Kept(at: Int, armed: Bool, instance: Int, held: Bool)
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
    /// Whether their delivery is held back until the clock next moves.
    deaf: Bool,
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
    deaf: False,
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
                Kept(at:, armed: True, instance: armings + 1, held: False),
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

/// The deadlines due and not held back: those offered to fire.
fn due_in(model: Model) -> List(#(Int, Int)) {
  dict.to_list(model.deadlines)
  |> list.filter(fn(one) {
    { one.1 }.armed && { one.1 }.at <= model.now && !{ one.1 }.held
  })
  |> list.map(fn(one) { #(one.0, { one.1 }.at) })
  |> list.sort(compare)
}

fn compare(a: #(Int, Int), b: #(Int, Int)) {
  int.compare(a.0, b.0) |> order.break_tie(int.compare(a.1, b.1))
}

/// The model after a move: the state, the deadlines, and, if nothing is
/// armed after it, nothing owed, each answer owed answered with the state
/// it rests in.
fn after(model: Model, next: Next(State, Timer)) -> Model {
  let #(deadlines, armings) = moved(model.deadlines, model.armings, next)
  let model = Model(..model, state: next.state, deadlines:, armings:)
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
}

fn generate(random: Random, now: Int) -> #(Input, Random) {
  let #(kind, random) = next(random, 20)
  case kind {
    14 | 15 -> {
      let #(index, random) = next(random, 1000)
      #(Resend(index), random)
    }
    16 | 17 -> {
      let #(rule, random) = next(random, 4)
      case rule {
        0 -> {
          let #(kind, random) = next(random, 9)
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
    18 -> {
      let #(index, random) = next(random, 1000)
      #(Replay(index), random)
    }
    19 -> #(Restart, random)
    _ -> ordinary(random, kind, now)
  }
}

/// A step with no fault, of `kind` below 14: a send below 9.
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
    6 -> #(Send(Meddle(wait, answer_now)), random)
    7 -> #(Send(Finish(answer_now)), random)
    8 -> #(Send(Reject), random)
    9 | 10 | 11 -> #(FireDue(wait), random)
    12 -> #(Ring, random)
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
  step(world(rig), Random(seed), seed, 0, start(), Trail(dict.new(), []))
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
      let #(input, random) = generate(random, model.now)
      let where = fn(what) {
        "seed "
        <> int.to_string(seed)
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
      }
      set(world.switch, 0)
      let trail = agrees(world, model, trail, where)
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
      let #(#(wait, _), _) = pick(Random(index + 7), due)
      let assert Ok(work) = list.key_find(offered, wait)
      let assert Ok(kept) = dict.get(model.deadlines, wait)
      case crash {
        True -> {
          set(world.switch, firing)
          let done = listing.perform(world.system, work)
          assert tripped(world.switch) as where("the rules did not run")
          let assert Retrying(..) = done
            as where("a crashed firing came to " <> string.inspect(done))
          Model(
            ..model,
            deadlines: dict.insert(
              model.deadlines,
              wait,
              Kept(..kept, held: True),
            ),
          )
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
  case model.deaf, crash {
    // Held back: nothing is offered until the clock moves.
    True, _ -> #(model, trail)
    False, True -> {
      set(world.switch, hearing)
      let #(_, deliveries) = offered(world)
      let assert [work] = deliveries
        as where("offered " <> string.inspect(deliveries))
      let done = listing.perform(world.system, work)
      assert tripped(world.switch) as where("the rules did not run")
      let assert Retrying(..) = done
        as where("a crashed delivery came to " <> string.inspect(done))
      #(Model(..model, deaf: True), trail)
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
      let model = after(Model(..model, unheard: model.unheard - 1), next)
      heard(
        world,
        model,
        Trail(..trail, deliveries: [work, ..trail.deliveries]),
        where,
      )
    }
  }
}

/// The clock moves on; once it moved, nothing is held back.
fn advanced(world: World, model: Model, minutes: Int) -> Model {
  memory.set(world.clock, to: minute(model.now + minutes))
  let model = Model(..model, now: model.now + minutes)
  case minutes > 0 {
    True ->
      Model(
        ..model,
        deadlines: dict.map_values(model.deadlines, fn(_, kept) {
          Kept(..kept, held: False)
        }),
        deaf: False,
      )
    False -> model
  }
}

/// Work spent performed again: a firing that fired, or whose deadline was
/// declared at another instant or dropped, or a delivery that settled.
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
        Ok(kept) if kept.instance == instance && kept.armed -> Error(Nil)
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
/// last offered, it claimed: held back until the clock moves.
fn restarted(world: World, model: Model) -> #(World, Model) {
  let world =
    started(world.rig, world.backend, world.clock, world.switch, [
      world.system,
      ..world.former
    ])
  let claimed = list.map(due_in(model), fn(one) { one.0 })
  let deadlines =
    dict.map_values(model.deadlines, fn(wait, kept) {
      case list.contains(claimed, wait) {
        True -> Kept(..kept, held: True)
        False -> kept
      }
    })
  #(world, Model(..model, deadlines:, deaf: model.deaf || model.unheard > 0))
}

/// The backend agrees with the model. And the trail, with the firings
/// offered now.
fn agrees(world: World, model: Model, trail: Trail, where) -> Trail {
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
  assert armed != [] || owed == [] as where("owes at rest")
  // Offered to fire: exactly what is due by the model and not held back.
  let #(firings, deliveries) = offered(world)
  assert list.map(firings, fn(one) { one.0 }) |> list.sort(int.compare)
    == list.map(due_in(model), fn(one) { one.0 })
    as where("offered other than due: " <> string.inspect(firings))
  // A delivery offered exactly when a fact is unheard and not held back.
  let hearing = case model.unheard > 0 && !model.deaf {
    True -> 1
    False -> 0
  }
  assert list.length(deliveries) == hearing
    as where("deliveries offered: " <> string.inspect(deliveries))
  Trail(
    ..trail,
    firings: list.fold(firings, trail.firings, fn(seen, one) {
      let assert Ok(kept) = dict.get(model.deadlines, one.0)
      dict.insert(seen, one.1, #(one.0, kept.instance))
    }),
  )
}
