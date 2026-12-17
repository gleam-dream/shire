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

import canton.{Applied, Owed, Refused}
import canton/contract.{type Codec, Codec, DecodeError}
import canton/memory
import canton/system.{type Context, type System, Settled}
import canton/work.{Deliver, Fire}
import canton/workflow.{
  type Answering, type Next, AnswerAtRest, AnswerNow, Keep, Rest, Wait,
}
import canton_conformance/rig.{type Rig}
import canton_conformance/support/codecs
import canton_conformance/support/listing
import canton_conformance/support/origin.{type Origin}
import canton_conformance/support/random.{type Random, Random, next, pick}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/order
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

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
          canton.disarm(Timeout(wait)),
          canton.arm(at: minute(1000), timer: Timeout(wait)),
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

type World {
  World(
    system: System(Origin),
    clock: memory.Clock,
    run: Context(State, Command, Timer, State, Nil, Origin),
    bell: Context(Nil, Nil, canton.NoTimer, Nil, Nil, Origin),
  )
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: minute(0))
  let run =
    canton.context(
      named: contract.name("run"),
      storage: rig.storage(rig, fn(_) { State(0, []) }),
      evolve: workflow.evolve,
    )
    |> canton.accepts_answering(
      contract.inbox(
        of: contract.name("run"),
        commands: codecs.term(),
        key: fn(_) { contract.partition("p") },
      )
        |> contract.answering(with: codecs.term()),
      decide: workflow.deciding(decide),
      answer: fn(_command, state: State, _changes) { state },
    )
    |> canton.hears(
      [
        canton.on_fact(topic(), from: canton.FromBeginning, as_heard: fn(_) {
          [#(contract.partition("p"), Nil)]
        }),
      ],
      react: workflow.reacting(react),
    )
    |> canton.timers(codec: timers(), fire: workflow.reacting(fire))
  let bell =
    canton.context(
      named: contract.name("bell"),
      storage: rig.storage(rig, fn(_) { Nil }),
      evolve: canton.keeps_nothing,
    )
    |> canton.accepts(
      contract.inbox(
        of: contract.name("bell"),
        commands: codecs.term(),
        key: fn(_) { contract.partition("b") },
      ),
      decide: fn(_, _, _) {
        canton.Accept([Nil], [canton.announce(topic(), Nil)])
      },
    )
  let #(plan, run_handle) =
    system.plan(origins: origin.codec()) |> system.add(run)
  let #(plan, bell_handle) = system.add(plan, bell)
  let assert Ok(started) = system.start(plan, on: rig.backend(rig, clock))
  let assert Ok(run) = system.get(started, run_handle)
  let assert Ok(bell) = system.get(started, bell_handle)
  World(started, clock, run, bell)
}

// The model.

/// A deadline as the model keeps it: its minute, and whether it is armed
/// or fired.
type Kept {
  Kept(at: Int, armed: Bool)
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
  )
}

/// Where a move leaves the deadlines: a wait keeps each it declares at the
/// minute it has, armed or fired, arms each new or moved, and forgets the
/// others; a rest forgets them all; a keep leaves them.
fn moved(deadlines: Dict(Int, Kept), next: Next(State, Timer)) {
  case next {
    Rest(..) -> dict.new()
    Keep(..) -> deadlines
    Wait(until:, ..) ->
      workflow.deadlines(until)
      |> list.map(fn(one) {
        let wait = one.fires.wait
        let at = minute_of(one.at)
        case dict.get(deadlines, wait) {
          Ok(kept) if kept.at == at -> #(wait, kept)
          _ -> #(wait, Kept(at:, armed: True))
        }
      })
      |> dict.from_list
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

fn compare(a: #(Int, Int), b: #(Int, Int)) {
  int.compare(a.0, b.0) |> order.break_tie(int.compare(a.1, b.1))
}

/// The model after a move: the state, the deadlines, and, if nothing is
/// armed after it, nothing owed.
fn after(model: Model, next: Next(State, Timer)) -> Model {
  let model =
    Model(..model, state: next.state, deadlines: moved(model.deadlines, next))
  case armed_in(model) {
    [] -> Model(..model, owed: [])
    _ -> model
  }
}

type Input {
  Send(Command)
  /// Fire the one of the deadlines due at this index, if any is.
  FireDue(index: Int)
  Ring
  Advance(minutes: Int)
}

fn generate(random: Random, now: Int) -> #(Input, Random) {
  let #(kind, random) = next(random, 14)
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

/// One seed's run: `length` random steps, each checked against the model.
pub fn check(rig: Rig, seed: Int) -> Nil {
  let world = world(rig)
  step(world, Random(seed), seed, 0, Model(State(0, []), dict.new(), [], 0))
}

fn step(world: World, random: Random, seed: Int, n: Int, model: Model) -> Nil {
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
      let model = case input {
        Send(command) -> sent(world, model, n, command, where)
        FireDue(index) -> fired(world, model, index, where)
        Ring -> rang(world, model, n, where)
        Advance(minutes) -> {
          memory.set(world.clock, to: minute(model.now + minutes))
          Model(..model, now: model.now + minutes)
        }
      }
      agrees(world, model, where)
      step(world, random, seed, n + 1, model)
    }
  }
}

fn sent(world: World, model: Model, n: Int, command: Command, where) -> Model {
  let id = "c" <> int.to_string(n)
  let answer = system.send(world.run, contract.id(id), origin.a_test(), command)
  case decide(model.state, minute(model.now), command) {
    Error(Nil) -> {
      assert answer == Refused(Nil) as where("not refused")
      model
    }
    Ok(answering) -> {
      let after = after(model, answering.next)
      let rests = armed_in(after) == []
      case answering, rests {
        AnswerAtRest(_), False -> {
          assert answer == Owed as where("not owed")
          Model(..after, owed: list.append(model.owed, [id]))
        }
        _, _ -> {
          assert answer == Applied(after.state)
            as where("not answered: " <> string.inspect(answer))
          after
        }
      }
    }
  }
}

/// The firings offered, by wait, as the backend lists them.
fn offered(world: World) -> List(#(Int, work.Work)) {
  listing.pending(world.system)
  |> list.filter_map(fn(work) {
    case work {
      Fire(timer) ->
        case timers().decode(timer.signal) {
          Ok(Timeout(wait)) -> Ok(#(wait, work))
          Error(_) -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

fn fired(world: World, model: Model, index: Int, where) -> Model {
  let due =
    armed_in(model)
    |> list.filter(fn(one) { one.1 <= model.now })
  let offered = offered(world)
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
      assert listing.perform(world.system, work) == Settled
        as where("the firing did not settle")
      let assert Ok(kept) = dict.get(model.deadlines, wait)
      let spent =
        Model(
          ..model,
          deadlines: dict.insert(
            model.deadlines,
            wait,
            Kept(..kept, armed: False),
          ),
        )
      let assert Ok(next) = fire(model.state, minute(model.now), Timeout(wait))
      after(spent, next)
    }
  }
}

fn rang(world: World, model: Model, n: Int, where) -> Model {
  assert system.send(
      world.bell,
      contract.id("ring" <> int.to_string(n)),
      origin.a_test(),
      Nil,
    )
    == Applied(Nil)
  // What was rung is heard: every delivery pending performed.
  let delivered =
    listing.pending(world.system)
    |> list.filter(fn(work) {
      case work {
        Deliver(..) -> True
        _ -> False
      }
    })
    |> list.map(listing.perform(world.system, _))
  assert list.all(delivered, fn(done) { done == Settled })
    as where("a delivery did not settle")
  let assert Ok(next) = react(model.state, minute(model.now), Nil)
  after(model, next)
}

/// The backend agrees with the model.
fn agrees(world: World, model: Model, where) -> Nil {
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
  // Nothing is offered to fire that is not due by the model.
  let due =
    armed_in(model)
    |> list.filter(fn(one) { one.1 <= model.now })
    |> list.map(fn(one) { one.0 })
  assert list.map(offered(world), fn(one) { one.0 }) |> list.sort(int.compare)
    == due
    as where("offered other than due")
  Nil
}
