//// For random sequences of commands and firings, from a seeded generator,
//// over a small workflow that waits on several deadlines at once, rests,
//// keeps its standing in the same state or a new one, and meddles with its
//// own deadlines' timers: the timers armed are always
//// the run's deadlines, each at its instant, but for one that fired and
//// was declared again unchanged, which stays spent; a run that rests has
//// nothing armed; `evolve` over a decision's changes gives the state the
//// rules moved to; and a command is owed exactly when the rules answer it
//// at rest and the run then waits, its answering changing nothing else.

import canton.{type Decision, type Effect, Accept, Owe, Reaction, Refuse}
import canton/contract
import canton/internal/effect
import canton/workflow.{
  type Answering, type Next, type Run, AnswerAtRest, AnswerNow, Keep, Rest,
  Resting, Wait, Waiting,
}
import canton_conformance/support/random.{type Random, Random, next}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/result
import gleam/set.{type Set}
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

const seeds = 100

const length = 40

/// The deadlines there are, each its own timer.
const waits = 3

type State {
  /// How many moves the rules made, and the deadlines they name: none once
  /// finished.
  State(moves: Int, waits: List(#(Int, Int)))
}

type Command {
  /// Wait on these deadlines: each a wait and the minute it is due.
  Go(waits: List(#(Int, Int)))
  /// Declare the same wait again, in a new state.
  Again
  /// Keep where it stands, in the same state.
  Hold
  /// Keep where it stands, in a new state.
  Mark
  /// Keep, disarming the timer of a deadline on its own.
  Disarm(wait: Int)
  /// Keep, arming the timer of a deadline on its own, at another instant.
  Rearm(wait: Int)
  Finish
  Reject
}

type Timer {
  Timeout(wait: Int)
}

/// Something heard, in any standing.
type Heard {
  Heard
}

fn minute(n: Int) -> Timestamp {
  timestamp.add(timestamp.from_unix_seconds(0), duration.minutes(n))
}

fn until(waits: List(#(Int, Int))) {
  let assert [#(wait, at), ..rest] = waits
  list.fold(
    rest,
    workflow.deadline(at: minute(at), fires: Timeout(wait)),
    fn(deadlines, one) {
      workflow.also(deadlines, at: minute(one.1), fires: Timeout(one.0))
    },
  )
}

/// Wait again on the deadlines the state names, if any, else rest.
fn restated(state: State) -> Next(State, Timer) {
  case state.waits {
    [] -> Rest(state, [])
    waits -> Wait(state, until: until(waits), effects: [])
  }
}

/// A command is answered now after an even number of moves, and when the
/// run next rests after an odd one.
fn decide(
  state: State,
  at: Timestamp,
  command: Command,
) -> Result(Answering(State, Timer), String) {
  use next <- result.map(rules(state, at, command))
  case int.is_even(state.moves) {
    True -> AnswerNow(next)
    False -> AnswerAtRest(next)
  }
}

fn rules(
  state: State,
  _at: Timestamp,
  command: Command,
) -> Result(Next(State, Timer), String) {
  let moved = State(..state, moves: state.moves + 1)
  case command {
    Go(waits) -> Ok(restated(State(state.moves + 1, waits)))
    Again -> Ok(restated(moved))
    Hold -> Ok(Keep(state, []))
    Mark -> Ok(Keep(moved, []))
    // Only the timer of a deadline it names is its own to meddle with.
    Disarm(wait) | Rearm(wait) ->
      case list.key_find(state.waits, wait), command {
        Error(Nil), _ -> Ok(Keep(state, []))
        Ok(_), Disarm(_) -> Ok(Keep(state, [canton.disarm(Timeout(wait))]))
        Ok(_), _ ->
          Ok(Keep(moved, [canton.arm(at: minute(99), timer: Timeout(wait))]))
      }
    Finish -> Ok(Rest(State(..moved, waits: []), []))
    Reject -> Error("rejected")
  }
}

/// A deadline that fires is declared again unchanged after a number of
/// moves one more than a multiple of three, is kept in a new state after
/// one two more, and is kept in the same state after a multiple of three.
fn fire(
  state: State,
  _at: Timestamp,
  _timer: Timer,
) -> Result(Next(State, Timer), String) {
  let moved = State(..state, moves: state.moves + 1)
  Ok(case state.moves % 3 {
    1 -> restated(moved)
    2 -> Keep(moved, [])
    _ -> Keep(state, [])
  })
}

/// What is heard declares again the deadlines the state names, in any
/// standing.
fn react(
  state: State,
  _at: Timestamp,
  _heard: Heard,
) -> Result(Next(State, Timer), String) {
  Ok(restated(State(..state, moves: state.moves + 1)))
}

type Input {
  Send(Command)
  Fire(wait: Int)
  Hear
}

fn generate(random: Random) -> #(Input, Random) {
  let #(kind, random) = next(random, 11)
  let #(wait, random) = next(random, waits)
  let #(at, random) = next(random, 3)
  case kind {
    0 | 1 -> {
      let #(more, random) = next(random, 2)
      let #(other, random) = next(random, waits)
      let waits = case more {
        0 -> [#(wait, at)]
        _ -> [#(wait, at), #(other, 2 - at)]
      }
      #(Send(Go(waits)), random)
    }
    2 -> #(Send(Again), random)
    3 -> #(Send(Hold), random)
    4 -> #(Send(Disarm(wait)), random)
    5 -> #(Send(Rearm(wait)), random)
    6 -> #(Send(Finish), random)
    7 -> #(Send(Reject), random)
    8 -> #(Fire(wait), random)
    9 -> #(Send(Mark), random)
    _ -> #(Hear, random)
  }
}

/// The timers armed, after the effects in order; an arm takes its timer
/// out of the spent ones.
fn armed(
  timers: #(Dict(Timer, Timestamp), Set(#(Timer, Timestamp))),
  effects: List(Effect(Timer)),
) {
  list.fold(effects, timers, fn(timers, one) {
    let #(armed, spent) = timers
    case canton.effect_data(one) {
      effect.Arm(at:, timer:) -> #(
        dict.insert(armed, timer, at),
        set.filter(spent, fn(one) { one.0 != timer }),
      )
      effect.Disarm(timer:) -> #(dict.delete(armed, timer), spent)
      _ -> timers
    }
  })
}

fn check(
  random: Random,
  left: Int,
  run: Run(State, Timer),
  timers: #(Dict(Timer, Timestamp), Set(#(Timer, Timestamp))),
) -> Nil {
  case left {
    0 -> Nil
    _ -> {
      let #(input, random) = generate(random)
      let now = minute(0)
      let #(run, timers) = case input {
        Send(command) ->
          case applied(workflow.deciding(decide)(run, now, command)) {
            Ok(#(changes, effects, owed)) -> {
              let moved = list.fold(changes, run, workflow.evolve)
              let assert Ok(answering) = decide(run.state, now, command)
              assert moved == after(run, answering.next)
              // Owed only when answered at rest and the run then waits.
              assert owed
                == case answering, moved.standing {
                  AnswerAtRest(_), Waiting(_) -> True
                  _, _ -> False
                }
              // The other answering moves the same, with the same effects.
              let other = case answering {
                AnswerNow(next) -> AnswerAtRest(next)
                AnswerAtRest(next) -> AnswerNow(next)
              }
              let assert Ok(#(other_changes, other_effects, _)) =
                applied(workflow.deciding(fn(_, _, _) { Ok(other) })(
                  run,
                  now,
                  command,
                ))
              assert #(other_changes, other_effects) == #(changes, effects)
              #(moved, armed(timers, effects))
            }
            Error(Nil) -> #(run, timers)
          }
        // Only a timer armed fires, and firing spends it.
        Fire(wait) -> {
          let timer = Timeout(wait)
          case dict.get(timers.0, timer) {
            Error(Nil) -> #(run, timers)
            Ok(at) -> {
              let timers = #(
                dict.delete(timers.0, timer),
                set.insert(timers.1, #(timer, at)),
              )
              reacted(run, now, fire, timer, timers)
            }
          }
        }
        Hear -> reacted(run, now, react, Heard, timers)
      }
      let #(armed, spent) = timers
      case run.standing {
        Resting -> {
          assert armed == dict.new()
        }
        Waiting(until:) -> {
          let deadlines =
            workflow.deadlines(of: until)
            |> list.map(fn(one) { #(one.fires, one.at) })
          // Every timer armed is a deadline, at its instant.
          assert list.all(dict.to_list(armed), list.contains(deadlines, _))
          // Every deadline is armed, or fired at that instant and spent.
          assert list.all(deadlines, fn(one) {
            dict.get(armed, one.0) == Ok(one.1) || set.contains(spent, one)
          })
        }
      }
      check(random, left - 1, run, timers)
    }
  }
}

/// A decision's changes and effects, and whether its answer is owed;
/// nothing for a refusal.
fn applied(
  decision: Decision(change, timer, refusal),
) -> Result(#(List(change), List(Effect(timer)), Bool), Nil) {
  case decision {
    Accept(changes, effects) -> Ok(#(changes, effects, False))
    Owe(changes, effects) -> Ok(#(changes, effects, True))
    Refuse(_) -> Error(Nil)
  }
}

fn reacted(
  run: Run(State, Timer),
  now: Timestamp,
  rules: fn(State, Timestamp, input) -> Result(Next(State, Timer), String),
  input: input,
  timers: #(Dict(Timer, Timestamp), Set(#(Timer, Timestamp))),
) {
  let assert Reaction(changes, effects) =
    workflow.reacting(rules)(run, now, input)
  let moved = list.fold(changes, run, workflow.evolve)
  let assert Ok(next) = rules(run.state, now, input)
  assert moved == after(run, next)
  #(moved, armed(timers, effects))
}

/// The run a move gives.
fn after(run: Run(State, Timer), next: Next(State, Timer)) {
  case next {
    Wait(state:, until:, ..) -> workflow.Run(state, Waiting(until))
    Rest(state:, ..) -> workflow.Run(state, Resting)
    Keep(state:, ..) -> workflow.Run(state, run.standing)
  }
}

pub fn the_timers_armed_are_always_the_runs_deadlines_test() {
  list.each(random.numbers(1, seeds), fn(seed) {
    let fresh =
      workflow.resting(fn(_) { State(0, []) })(contract.partition("p"))
    check(Random(seed), length, fresh, #(dict.new(), set.new()))
  })
}
