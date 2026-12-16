//// For random sequences of commands and firings, from a seeded generator,
//// over a small workflow that waits on several deadlines at once, rests,
//// and meddles with its own deadlines' timers: the timers armed are always
//// the run's deadlines, each at its instant, but for one that fired and
//// was declared again unchanged, which stays spent; a run that rests has
//// nothing armed; and `evolve` over a decision's changes gives the state
//// the rules moved to.

import canton.{type Effect, Accept, Reaction, Refuse}
import canton/internal/effect
import canton/workflow.{
  type Next, type Run, Rest, Resting, Wait, Waiting, Workflow,
}
import conformance/support/random.{type Random, Random, next}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/set.{type Set}
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

const seeds = 100

const length = 40

/// The deadlines there are, each its own signal.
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
  /// Stay where it is.
  Hold
  /// Stay, disarming the timer of a deadline on its own.
  Disarm(wait: Int)
  /// Stay, arming the timer of a deadline on its own, at another instant.
  Rearm(wait: Int)
  Finish
  Reject
}

type Signal {
  Timeout(wait: Int)
  /// Something heard, in any standing.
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
fn restated(state: State) -> Next(State, Signal) {
  case state.waits {
    [] -> Rest(state, [])
    waits -> Wait(state, until: until(waits), effects: [])
  }
}

fn decide(
  state: State,
  _at: Timestamp,
  command: Command,
) -> Result(Next(State, Signal), String) {
  let moved = State(..state, moves: state.moves + 1)
  case command {
    Go(waits) -> Ok(restated(State(state.moves + 1, waits)))
    Again -> Ok(restated(moved))
    Hold -> Ok(workflow.Stay([]))
    // Only the timer of a deadline it names is its own to meddle with.
    Disarm(wait) | Rearm(wait) ->
      case list.key_find(state.waits, wait), command {
        Error(Nil), _ -> Ok(workflow.Stay([]))
        Ok(_), Disarm(_) -> Ok(workflow.Stay([canton.disarm(Timeout(wait))]))
        Ok(_), _ ->
          Ok(workflow.Stay([canton.arm(at: minute(99), signal: Timeout(wait))]))
      }
    Finish -> Ok(Rest(State(..moved, waits: []), []))
    Reject -> Error("rejected")
  }
}

/// A deadline that fires is declared again unchanged after an odd number
/// of moves, and stays after an even one; what is heard declares again the
/// deadlines the state names, in any standing.
fn react(
  state: State,
  _at: Timestamp,
  signal: Signal,
) -> Result(Next(State, Signal), String) {
  Ok(case signal {
    Timeout(_) ->
      case int.is_odd(state.moves) {
        True -> restated(State(..state, moves: state.moves + 1))
        False -> workflow.Stay([])
      }
    Heard -> restated(State(..state, moves: state.moves + 1))
  })
}

fn flow() -> workflow.Workflow(State, Command, Signal, String) {
  Workflow(initial: State(0, []), decide:, react:)
}

type Input {
  Send(Command)
  Fire(wait: Int)
  Hear
}

fn generate(random: Random) -> #(Input, Random) {
  let #(kind, random) = next(random, 10)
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
    _ -> #(Hear, random)
  }
}

/// The timers armed, by signal, after the effects in order; an arm takes
/// its signal out of the spent ones.
fn armed(
  timers: #(Dict(Signal, Timestamp), Set(#(Signal, Timestamp))),
  effects: List(Effect(Signal)),
) {
  list.fold(effects, timers, fn(timers, one) {
    let #(armed, spent) = timers
    case canton.effect_data(one) {
      effect.Arm(at:, timer: signal) -> #(
        dict.insert(armed, signal, at),
        set.filter(spent, fn(one) { one.0 != signal }),
      )
      effect.Disarm(timer: signal) -> #(dict.delete(armed, signal), spent)
      _ -> timers
    }
  })
}

fn check(
  random: Random,
  left: Int,
  run: Run(State, Signal),
  timers: #(Dict(Signal, Timestamp), Set(#(Signal, Timestamp))),
) -> Nil {
  case left {
    0 -> Nil
    _ -> {
      let decider = workflow.decider(flow())
      let #(input, random) = generate(random)
      let now = minute(0)
      let #(run, timers) = case input {
        Send(command) ->
          case decider.decide(run, now, command) {
            Accept(changes, effects) | canton.Owe(changes, effects) -> {
              let moved = list.fold(changes, run, decider.evolve)
              let assert Ok(next) = decide(run.state, now, command)
              assert moved == after(run, next)
              #(moved, armed(timers, effects))
            }
            Refuse(_) -> #(run, timers)
          }
        // Only a timer armed fires, and firing spends it.
        Fire(wait) -> {
          let signal = Timeout(wait)
          case dict.get(timers.0, signal) {
            Error(Nil) -> #(run, timers)
            Ok(at) -> {
              let timers = #(
                dict.delete(timers.0, signal),
                set.insert(timers.1, #(signal, at)),
              )
              reacted(run, now, signal, timers)
            }
          }
        }
        Hear -> reacted(run, now, Heard, timers)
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

fn reacted(
  run: Run(State, Signal),
  now: Timestamp,
  signal: Signal,
  timers: #(Dict(Signal, Timestamp), Set(#(Signal, Timestamp))),
) {
  let decider = workflow.decider(flow())
  let assert Reaction(changes, effects) = decider.react(run, now, signal)
  let moved = list.fold(changes, run, decider.evolve)
  let assert Ok(next) = react(run.state, now, signal)
  assert moved == after(run, next)
  #(moved, armed(timers, effects))
}

/// The run a move gives.
fn after(run: Run(State, Signal), next: Next(State, Signal)) {
  case next {
    Wait(state:, until:, ..) -> workflow.Run(state, Waiting(until))
    Rest(state:, ..) -> workflow.Run(state, Resting)
    workflow.Stay(_) -> run
  }
}

pub fn the_timers_armed_are_always_the_runs_deadlines_test() {
  list.each(random.numbers(1, seeds), fn(seed) {
    check(Random(seed), length, workflow.initial_run(flow()), #(
      dict.new(),
      set.new(),
    ))
  })
}
