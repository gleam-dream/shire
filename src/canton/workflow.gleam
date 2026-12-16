//// A workflow: a decider whose every wait has a deadline. An author writes
//// one `step` from a state and a command to what comes `Next`: a `Wait`,
//// which cannot be built without its deadline (`within`) and the command
//// the deadline fires (`timeout`), or an `End`. And one `after`, from an
//// ended run's state and a command to the effects it takes, or a refusal:
//// since every wait has a deadline, a run can end while something it
//// asked or called is still to answer, and what comes after the end is
//// handled where it can be seen. `decider` compiles the workflow into an
//// ordinary `Decider` over a `Run`, run as any context's: there is no
//// second runtime.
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
//// - Once a run has ended, a command never reaches `step`: it goes to
////   `after`, with the state the run ended in. `Ok(effects)` is accepted
////   with no change and exactly those effects, in their order; `Error` is
////   refused. Either way the run's state and standing never change again,
////   an end stays an end, and the library arms no deadline. A refusal
////   follows the system's rule: owed to a direct caller or an asker, it is
////   recorded and sent; a late answer, result, fact or tell refused is
////   parked for a person.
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
import canton/contract.{type Codec, type DecodeError, Codec, DecodeError}
import canton/internal/effect
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}

/// A workflow's rules: its `initial` state; the `step` from a state and a
/// command to what comes next, or a refusal; and what a run that ended
/// does `after` with a command: the effects it takes, or a refusal.
pub type Workflow(state, command, refusal) {
  Workflow(
    initial: state,
    step: fn(state, command) -> Result(Next(state, command), refusal),
    after: fn(state, command) -> Result(List(Effect(command)), refusal),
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
  /// End in `state`. Nothing reaches `step` after this: every later
  /// command goes to `after`.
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
  /// It ended: no deadline is armed, nothing changes it any more, and a
  /// command goes to the workflow's `after`.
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

/// The codec of a run, given the codecs of its state and of its commands:
/// what a storage that writes text keeps a workflow's runs with. Each
/// field is written with its length, so any text the two codecs write is
/// read back as it was.
pub fn run_codec(
  state state: Codec(state),
  command command: Codec(command),
) -> Codec(Run(state, command)) {
  Codec(
    encode: fn(run: Run(state, command)) {
      let state = field(state.encode(run.state))
      case run.standing {
        NotStarted -> "not-started|" <> state
        Ended -> "ended|" <> state
        Waiting(within:, timeout:) -> {
          let #(seconds, nanoseconds) =
            duration.to_seconds_and_nanoseconds(within)
          "waiting|"
          <> int.to_string(seconds)
          <> "|"
          <> int.to_string(nanoseconds)
          <> "|"
          <> state
          <> field(command.encode(timeout))
        }
      }
    },
    decode: fn(text) {
      let unreadable = DecodeError("not a run: " <> text)
      case text {
        "not-started|" <> rest -> {
          use #(state, _) <- result.try(read_field(rest, state, unreadable))
          Ok(Run(state, NotStarted))
        }
        "ended|" <> rest -> {
          use #(state, _) <- result.try(read_field(rest, state, unreadable))
          Ok(Run(state, Ended))
        }
        "waiting|" <> rest -> {
          use #(seconds, rest) <- result.try(read_int(rest, unreadable))
          use #(nanoseconds, rest) <- result.try(read_int(rest, unreadable))
          use #(state, rest) <- result.try(read_field(rest, state, unreadable))
          use #(timeout, _) <- result.try(read_field(rest, command, unreadable))
          let within =
            duration.add(
              duration.seconds(seconds),
              duration.nanoseconds(nanoseconds),
            )
          Ok(Run(state, Waiting(within:, timeout:)))
        }
        _ -> Error(unreadable)
      }
    },
  )
}

/// A text with its length in bytes before it.
fn field(text: String) -> String {
  int.to_string(bit_array.byte_size(bit_array.from_string(text))) <> ":" <> text
}

/// A field `field` wrote, read with `codec`, and the text after it.
fn read_field(
  text: String,
  codec: Codec(a),
  unreadable: DecodeError,
) -> Result(#(a, String), DecodeError) {
  use #(size, rest) <- result.try(
    string.split_once(text, ":") |> result.replace_error(unreadable),
  )
  use size <- result.try(int.parse(size) |> result.replace_error(unreadable))
  let bytes = bit_array.from_string(rest)
  let total = bit_array.byte_size(bytes)
  use <- bool.guard(size < 0 || size > total, Error(unreadable))
  use one <- result.try(
    bit_array.slice(bytes, 0, size)
    |> result.try(bit_array.to_string)
    |> result.replace_error(unreadable),
  )
  use after <- result.try(
    bit_array.slice(bytes, size, total - size)
    |> result.try(bit_array.to_string)
    |> result.replace_error(unreadable),
  )
  use value <- result.map(codec.decode(one))
  #(value, after)
}

/// An integer and the `|` after it, and the text after that.
fn read_int(
  text: String,
  unreadable: DecodeError,
) -> Result(#(Int, String), DecodeError) {
  use #(number, rest) <- result.try(
    string.split_once(text, "|") |> result.replace_error(unreadable),
  )
  use number <- result.map(
    int.parse(number) |> result.replace_error(unreadable),
  )
  #(number, rest)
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
    Ended ->
      case workflow.after(run.state, command) {
        Ok(effects) -> Accept([], effects)
        Error(refusal) -> Refuse(refusal)
      }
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
