//// A workflow: a decider whose every wait has a deadline. An author writes
//// one `step` from a state and a command to what comes `Next`: a `Wait`,
//// which cannot be built without its deadline (`within`) and the command
//// the deadline fires (`timeout`), or an `End`. `decider` compiles the
//// workflow into an ordinary `Decider` over a `Run`, run as any context's:
//// there is no second runtime.
////
//// ## The deadline
////
//// A run's deadline is a timer of the library's (`canton.arm`), identified
//// by its timeout command. The compiled decider keeps it as the run says:
////
//// - A move into a wait arms its timeout to fire `within` after the move.
////   A move out of a wait disarms the timeout it leaves, unless the wait
////   it enters has the same timeout, whose new arming replaces it. After
////   an `End`, no deadline is armed.
//// - A move is a step whose `Next` differs from the run as it stands, in
////   state, duration or timeout. A `Stay`, or a step that leaves all three
////   as they were, is no move: nothing changes, and the deadline runs on
////   from when it was armed. A step the deadline itself caused always
////   restarts it.
//// - The command equal to the current wait's `timeout` is the deadline,
////   whoever sends it. If `step` refuses it, the run stays in its wait and
////   the deadline is armed again with the same `within`: a wait is never
////   left without one. Any other command `step` refuses is refused.
//// - A deadline armed by an earlier move never reaches `step`. Every move
////   that leaves a wait disarms or re-arms its timer, in the same commit as
////   the move, and a timer fires only if the instance offered is still the
////   one armed (`canton/work.TimerId`): a late firing of an earlier
////   instance runs nothing, even when the new wait has the same timeout.
//// - Once a run has ended, every command is accepted with no change and no
////   effect, and never reaches `step`: a late answer, result or deadline
////   changes nothing, and an end stays an end.
////
//// ## The order of effects
////
//// A step's own effects (`ask`, `tell`, `call`, `announce`, and its own
//// `arm` and `disarm`) pass through untouched and first, in the order the
//// step gave them. The deadline's come after them: the disarm of the wait
//// left, then the arming of the wait entered. So whatever the step's own
//// effects did to a timeout command, its timer ends as the run says. On a
//// step that is no move, if the step's own effects arm or disarm the
//// current timeout, the deadline is armed again after them, afresh.
////
//// ## The initial run
////
//// The workflow names its `initial` state; the storage owns the run of a
//// partition that holds nothing, and is given `not_started(workflow)` for
//// it, as in
//// `memory.storage(workflow.not_started(flow))`.

import canton.{type Decider, type Effect, Accept, Decider, Refuse}
import canton/internal/effect
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration.{type Duration}

/// A workflow's rules: its `initial` state, and the `step` from a state and
/// a command to what comes next, or a refusal.
pub type Workflow(state, command, refusal) {
  Workflow(
    initial: state,
    step: fn(state, command) -> Result(Next(state, command), refusal),
  )
}

/// What a step moves a run to, with its own effects.
pub type Next(state, command) {
  /// Wait in `state` for at most `within`: then the deadline fires
  /// `timeout`, a command of the run's own partition.
  Wait(
    state: state,
    within: Duration,
    timeout: command,
    effects: List(Effect(command)),
  )
  /// End in `state`. Nothing reaches `step` after this.
  End(state: state, effects: List(Effect(command)))
  /// Nothing changes: the run stays as it stands, in its wait with its
  /// deadline running on from when it was armed (or not started), with
  /// the step's own effects.
  Stay(effects: List(Effect(command)))
}

/// A run of a workflow, as its storage keeps it: its state, and where it
/// stands. Plain data: a screen shows it, a migration changes it.
pub type Run(state, command) {
  Run(state: state, standing: Standing(command))
}

/// Where a run stands.
pub type Standing(command) {
  /// No step has moved it: it holds the workflow's initial state, and no
  /// deadline is armed.
  NotStarted
  /// It waits, for at most `within` from the move that entered the wait,
  /// after which its deadline fires `timeout`.
  Waiting(within: Duration, timeout: command)
  /// It ended: no deadline is armed, and nothing changes it any more.
  Ended
}

/// The one change of a workflow's decider: the run moved, to a wait or to
/// its end. A run never moves back to `NotStarted`.
pub type Moved(state, command) {
  /// It moved to wait in `state`, for at most `within`, on `timeout`.
  MovedToWait(state: state, within: Duration, timeout: command)
  /// It moved to its end, in `state`.
  MovedToEnd(state: state)
}

/// The run of a partition that holds nothing: the workflow's initial state,
/// not started. What its storage loads for such a partition.
pub fn not_started(
  workflow: Workflow(state, command, refusal),
) -> Run(state, command) {
  Run(workflow.initial, NotStarted)
}

/// The workflow as a decider over its runs. See the module's documentation
/// for how it keeps the deadline.
pub fn decider(
  workflow: Workflow(state, command, refusal),
) -> Decider(Run(state, command), command, Moved(state, command), refusal) {
  Decider(decide: fn(run, command) { decide(workflow, run, command) }, evolve:)
}

/// A run after one change: where the change says it moved.
pub fn evolve(
  _run: Run(state, command),
  moved: Moved(state, command),
) -> Run(state, command) {
  case moved {
    MovedToWait(state:, within:, timeout:) ->
      Run(state, Waiting(within:, timeout:))
    MovedToEnd(state:) -> Run(state, Ended)
  }
}

fn decide(
  workflow: Workflow(state, command, refusal),
  run: Run(state, command),
  command: command,
) -> canton.Decision(command, Moved(state, command), refusal) {
  case run.standing {
    Ended -> Accept([], [])
    NotStarted ->
      case workflow.step(run.state, command) {
        Error(refusal) -> Refuse(refusal)
        Ok(next) -> moved(run, next, fired: False)
      }
    Waiting(within:, timeout:) -> {
      let fired = command == timeout
      case workflow.step(run.state, command) {
        Error(refusal) if !fired -> Refuse(refusal)
        Error(_) -> Accept([], [canton.arm(within, timeout)])
        Ok(next) -> moved(run, next, fired:)
      }
    }
  }
}

/// The decision of a step that gave `next`: its move, if it is one, with
/// the step's own effects and, after them, the deadline's.
fn moved(
  run: Run(state, command),
  next: Next(state, command),
  fired fired: Bool,
) -> canton.Decision(command, Moved(state, command), refusal) {
  let #(change, effects) = case next {
    Wait(state:, within:, timeout:, effects:) -> #(
      Some(MovedToWait(state:, within:, timeout:)),
      effects,
    )
    End(state:, effects:) -> #(Some(MovedToEnd(state:)), effects)
    Stay(effects:) -> #(None, effects)
  }
  let to = case change {
    Some(change) -> evolve(run, change)
    None -> run
  }
  let changes = case to == run, change {
    False, Some(change) -> [change]
    _, _ -> []
  }
  let deadline = case to == run && !fired, run.standing {
    // No move: the deadline runs on, unless the step's own effects touched
    // its timer.
    True, Waiting(within:, timeout:) ->
      case list.any(effects, touches(_, timeout)) {
        True -> [canton.arm(within, timeout)]
        False -> []
      }
    _, _ -> deadline(run.standing, to.standing)
  }
  Accept(changes, list.append(effects, deadline))
}

/// The deadline's effects of a move from one standing to another: the
/// disarm of the wait left, unless the wait entered has the same timeout,
/// then the arming of the wait entered.
fn deadline(
  from: Standing(command),
  to: Standing(command),
) -> List(Effect(command)) {
  let left = case from, to {
    Waiting(timeout: old, ..), Waiting(timeout: new, ..) if old == new -> []
    Waiting(timeout: old, ..), _ -> [canton.disarm(old)]
    _, _ -> []
  }
  let entered = case to {
    Waiting(within:, timeout:) -> [canton.arm(within, timeout)]
    NotStarted | Ended -> []
  }
  list.append(left, entered)
}

/// Whether an effect arms or disarms the timer of `command`.
fn touches(one: Effect(command), command: command) -> Bool {
  case canton.effect_data(one) {
    effect.Arm(command: armed, ..) -> armed == command
    effect.Disarm(command: disarmed) -> disarmed == command
    _ -> False
  }
}
