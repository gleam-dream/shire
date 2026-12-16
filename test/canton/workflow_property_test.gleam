//// For random command sequences, from a seeded generator, over a small
//// workflow whose own effects meddle with its timeouts: a run that waits
//// has exactly one armed deadline, its own timeout; a run that has not
//// started or has ended has none; after the end a command reaches `after`,
//// never `step`, its effects pass through as they are, and the run never
//// changes again; and `evolve` over a decision's changes gives the state
//// `step` returned.

import canton.{type Effect, Accept, Defer, Refuse}
import canton/internal/effect
import canton/workflow.{
  type Next, type Run, End, Ended, NotStarted, Wait, Waiting, Workflow,
}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/time/duration
import support/random.{type Random, Random, next}

const seeds = 100

const length = 40

/// The waits there are, each on its own timeout.
const waits = 3

type State {
  /// How many moves the rules made, and the wait they are in.
  State(moves: Int, wait: Int)
}

type Command {
  /// Move to the wait `wait`.
  Go(wait: Int)
  /// Stay where it is: no move.
  Stay
  /// Stay, disarming the timeout of the wait `wait` on its own.
  Disarm(wait: Int)
  /// Stay, arming the current timeout on its own, for a minute.
  Rearm
  /// The deadline of the wait `wait`.
  Timeout(wait: Int)
  /// End, arming the timeout of the wait it leaves on its own.
  Finish
  Reject
}

fn within(wait: Int) {
  duration.minutes(wait + 1)
}

/// The same wait, restated in a new state: a move, on the same timeout.
fn restated(state: State) -> Next(State, Command) {
  Wait(state, within(state.wait), Timeout(state.wait), [])
}

fn step(
  state: State,
  command: Command,
) -> Result(Next(State, Command), String) {
  case command {
    Go(wait) ->
      Ok(Wait(State(state.moves + 1, wait), within(wait), Timeout(wait), []))
    Stay -> Ok(workflow.Stay([]))
    Disarm(wait) -> Ok(workflow.Stay([canton.disarm(Timeout(wait))]))
    // Before any move there is no timeout of its own to meddle with.
    Rearm if state.moves == 0 -> Ok(workflow.Stay([]))
    Rearm ->
      Ok(workflow.Stay([canton.arm(duration.minutes(1), Timeout(state.wait))]))
    // The rules refuse a deadline after an even number of moves.
    Timeout(wait) if wait == state.wait ->
      case int.is_even(state.moves) {
        True -> Error("not now")
        False -> Ok(restated(State(..state, moves: state.moves + 1)))
      }
    Timeout(_) -> Error("not this wait")
    // Before any move there is no timeout of its own to meddle with.
    Finish if state.moves == 0 -> Ok(End(state, []))
    Finish -> Ok(End(state, [canton.arm(within(0), Timeout(state.wait))]))
    Reject -> Error("rejected")
  }
}

/// After the end: a rejection is refused, a timeout is taken with nothing,
/// and anything else is taken with a timer of the workflow's own.
fn after(
  state: State,
  command: Command,
) -> Result(List(Effect(Command)), String) {
  case command {
    Reject -> Error("ended after " <> int.to_string(state.moves))
    Timeout(_) -> Ok([])
    _ -> Ok([canton.arm(duration.minutes(1), Stay), canton.disarm(Stay)])
  }
}

fn flow() -> workflow.Workflow(State, Command, String) {
  Workflow(initial: State(0, 0), step:, after:)
}

fn generate(random: Random) -> #(Command, Random) {
  let #(kind, random) = next(random, 9)
  let #(wait, random) = next(random, waits)
  case kind {
    0 | 1 -> #(Go(wait), random)
    2 -> #(Stay, random)
    3 -> #(Disarm(wait), random)
    4 -> #(Rearm, random)
    5 | 6 -> #(Timeout(wait), random)
    7 -> #(Finish, random)
    _ -> #(Reject, random)
  }
}

/// Which timeouts are armed, by the effects in order.
fn armed(timers: Dict(Command, Bool), effects: List(Effect(Command))) {
  list.fold(effects, timers, fn(timers, one) {
    case canton.effect_data(one) {
      effect.Arm(command:, ..) -> dict.insert(timers, command, True)
      effect.Disarm(command:) -> dict.insert(timers, command, False)
      _ -> timers
    }
  })
}

fn armed_deadlines(timers: Dict(Command, Bool)) -> List(Command) {
  dict.to_list(timers)
  |> list.filter_map(fn(one) {
    case one {
      #(Timeout(_) as timeout, True) -> Ok(timeout)
      _ -> Error(Nil)
    }
  })
}

fn check(
  random: Random,
  left: Int,
  run: Run(State, Command),
  timers: Dict(Command, Bool),
) -> Nil {
  case left {
    0 -> Nil
    _ -> {
      let #(command, random) = generate(random)
      let decider = workflow.decider(flow())
      let decision = decider.decide(run, command)
      let #(run, timers) = case decision {
        Accept(changes, effects) -> {
          let moved = list.fold(changes, run, decider.evolve)
          // The state is the one `step` moved to, unless the run had
          // ended or `step` refused its deadline.
          let expected = case run.standing, step(run.state, command) {
            Ended, _ -> run.state
            _, Ok(workflow.Wait(state:, ..))
            | _, Ok(workflow.End(state:, ..))
            -> state
            _, Ok(workflow.Stay(_)) -> run.state
            _, Error(_) -> run.state
          }
          assert moved.state == expected
          // An end stays an end.
          assert run.standing != Ended || changes == []
          #(moved, armed(timers, effects))
        }
        Refuse(_) -> #(run, timers)
        Defer(_) -> panic as "a workflow never defers"
      }
      case run.standing {
        NotStarted -> {
          assert armed_deadlines(timers) == []
        }
        Waiting(timeout:, ..) -> {
          assert armed_deadlines(timers) == [timeout]
        }
        Ended -> {
          assert armed_deadlines(timers) == []
          // A command reaches `after`, never `step`: its effects pass
          // through as they are, and the run stays as it ended.
          let #(late, _) = generate(random)
          let decision = decider.decide(run, late)
          assert decision
            == case after(run.state, late) {
              Ok(effects) -> Accept([], effects)
              Error(refusal) -> Refuse(refusal)
            }
        }
      }
      check(random, left - 1, run, timers)
    }
  }
}

pub fn a_run_always_holds_exactly_its_own_deadline_test() {
  list.each(random.numbers(1, seeds), fn(seed) {
    check(Random(seed), length, workflow.not_started(flow()), dict.new())
  })
}
