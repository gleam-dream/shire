//// A workflow's decider, compared as `Decision` values with no backend:
//// every wait arms its deadline, every move out of a wait disarms it, a
//// refused deadline is armed again, after the end a command reaches
//// `after` and never `step`, and the workflow's own effects pass through
//// before the deadline's.

import canton.{type Decision, Accept, Refuse}
import canton/contract
import canton/workflow.{
  type Moved, type Run, End, Ended, MovedToEnd, MovedToWait, NotStarted, Run,
  Stay, Wait, Waiting, Workflow,
}
import gleam/list
import gleam/string
import gleam/time/duration

type Command {
  Open
  /// Changes nothing.
  Poke
  /// Moves to another wait, with another timeout.
  Answer(text: String)
  /// Moves to another state, waiting on the same timeout.
  Touch
  /// Changes nothing, but arms or disarms the current timeout itself.
  Meddle
  Close
  /// Closes, arming the timeout of the wait it leaves on its own.
  CloseAndArm
  Bad
  /// The deadline of the wait "open".
  Late
  /// The deadline of the wait "answered".
  LateAnswer
  /// A timer of the workflow's own.
  Remind(text: String)
  /// Stays as the run stands, with an effect of its own.
  Nudge
}

fn hour() {
  duration.hours(1)
}

fn own(text: String) -> canton.Effect(Command) {
  canton.arm(duration.minutes(5), Remind(text))
}

fn step(
  state: String,
  command: Command,
) -> Result(workflow.Next(String, Command), String) {
  case state, command {
    "new", Open -> Ok(Wait("open", hour(), Late, [own("opened")]))
    "new", Nudge -> Ok(Stay([]))
    "open", Nudge -> Ok(Stay([own("nudged")]))
    "touched", Late -> Ok(Stay([own("again")]))
    "open", Poke -> Ok(Wait("open", hour(), Late, []))
    "open", Late -> Ok(Wait("open", hour(), Late, [own("late")]))
    "open", Touch -> Ok(Wait("touched", hour(), Late, []))
    "open", Meddle -> Ok(Wait("open", hour(), Late, [canton.disarm(Late)]))
    "open", Answer(text) ->
      Ok(Wait("answered", duration.hours(2), LateAnswer, [own(text)]))
    "open", Close -> Ok(End("closed", [own("closed")]))
    "open", CloseAndArm -> Ok(End("closed", [canton.arm(hour(), Late)]))
    "answered", Close -> Ok(End("closed", []))
    "answered", Late -> Ok(Wait("answered", hour(), LateAnswer, []))
    _, Bad -> Error("bad")
    _, _ -> Error("unexpected")
  }
}

/// What an ended run says to a command: a late `Answer` is let go with an
/// effect of its own, `Remind` gives effects that touch the timeouts, a
/// late deadline is taken, and anything else is refused.
fn after(
  state: String,
  command: Command,
) -> Result(List(canton.Effect(Command)), String) {
  case command {
    Answer(text) -> Ok([own("let go: " <> text)])
    Remind(text) ->
      Ok([own(text), canton.arm(hour(), Late), canton.disarm(LateAnswer)])
    Late | LateAnswer -> Ok([])
    _ -> Error("ended " <> state)
  }
}

fn flow() -> workflow.Workflow(String, Command, String) {
  Workflow(initial: "new", step:, after:)
}

fn decide(
  run: Run(String, Command),
  command: Command,
) -> Decision(Command, Moved(String, Command), String) {
  workflow.decider(flow()).decide(run, command)
}

fn open() -> Run(String, Command) {
  Run("open", Waiting(hour(), Late))
}

fn answered() -> Run(String, Command) {
  Run("answered", Waiting(duration.hours(2), LateAnswer))
}

pub fn a_run_starts_with_the_initial_state_and_nothing_armed_test() {
  assert workflow.not_started(flow()) == Run("new", NotStarted)
}

pub fn entering_a_wait_arms_its_deadline_after_the_own_effects_test() {
  assert decide(workflow.not_started(flow()), Open)
    == Accept([MovedToWait("open", hour(), Late)], [
      own("opened"),
      canton.arm(hour(), Late),
    ])
}

pub fn moving_to_another_wait_disarms_the_old_deadline_and_arms_the_new_test() {
  assert decide(open(), Answer("yes"))
    == Accept([MovedToWait("answered", duration.hours(2), LateAnswer)], [
      own("yes"),
      canton.disarm(Late),
      canton.arm(duration.hours(2), LateAnswer),
    ])
}

pub fn moving_to_another_wait_on_the_same_timeout_arms_it_afresh_test() {
  // Arming a command again replaces its instance: no disarm is needed.
  assert decide(open(), Touch)
    == Accept([MovedToWait("touched", hour(), Late)], [canton.arm(hour(), Late)])
}

pub fn ending_disarms_the_deadline_test() {
  assert decide(open(), Close)
    == Accept([MovedToEnd("closed")], [own("closed"), canton.disarm(Late)])
}

pub fn a_step_that_changes_nothing_lets_the_deadline_run_on_test() {
  assert decide(open(), Poke) == Accept([], [])
}

pub fn the_deadline_firing_into_the_same_wait_arms_it_again_test() {
  assert decide(open(), Late)
    == Accept([], [own("late"), canton.arm(hour(), Late)])
}

pub fn a_refused_command_leaves_the_wait_and_its_deadline_test() {
  assert decide(open(), Bad) == Refuse("bad")
}

pub fn a_refused_deadline_is_armed_again_with_its_duration_test() {
  assert decide(answered(), LateAnswer)
    == Accept([], [canton.arm(duration.hours(2), LateAnswer)])
}

pub fn a_refused_command_before_the_first_move_is_refused_test() {
  assert decide(workflow.not_started(flow()), Bad) == Refuse("bad")
}

pub fn after_the_end_a_command_reaches_after_not_step_test() {
  let ended = Run("closed", Ended)
  // `step` would refuse a late answer in "closed"; `after` lets it go.
  assert decide(ended, Answer("yes")) == Accept([], [own("let go: yes")])
  // `step` would take `Open` from "new"; after the end it is refused.
  assert decide(Run("new", Ended), Open) == Refuse("ended new")
  assert decide(ended, Bad) == Refuse("ended closed")
  assert decide(ended, Close) == Refuse("ended closed")
  assert decide(ended, Late) == Accept([], [])
}

pub fn after_the_end_own_effects_pass_through_and_no_deadline_is_armed_test() {
  // Its own effects touch a timeout: the library adds nothing after them.
  assert decide(Run("closed", Ended), Remind("x"))
    == Accept([], [
      own("x"),
      canton.arm(hour(), Late),
      canton.disarm(LateAnswer),
    ])
}

pub fn an_ended_run_never_changes_test() {
  let ended = Run("closed", Ended)
  let decider = workflow.decider(flow())
  list.each(
    [Open, Poke, Answer("a"), Touch, Meddle, Close, CloseAndArm, Bad, Late],
    fn(command) {
      case decide(ended, command) {
        Accept(changes, _) -> {
          assert changes == []
          assert list.fold(changes, ended, decider.evolve) == ended
        }
        Refuse(_) -> Nil
        canton.Defer(_) -> panic as "a workflow never defers"
      }
    },
  )
}

pub fn own_effects_that_touch_the_timeout_without_a_move_restart_it_test() {
  assert decide(open(), Meddle)
    == Accept([], [canton.disarm(Late), canton.arm(hour(), Late)])
}

pub fn the_deadline_wins_over_own_effects_on_the_wait_it_leaves_test() {
  assert decide(open(), CloseAndArm)
    == Accept([MovedToEnd("closed")], [
      canton.arm(hour(), Late),
      canton.disarm(Late),
    ])
}

pub fn evolve_gives_the_run_the_step_moved_to_test() {
  let decider = workflow.decider(flow())
  assert decider.evolve(open(), MovedToEnd("closed")) == Run("closed", Ended)
  assert decider.evolve(
      workflow.not_started(flow()),
      MovedToWait("answered", duration.hours(2), LateAnswer),
    )
    == answered()
}

pub fn only_the_current_timeout_is_a_deadline_test() {
  // Waiting on `LateAnswer`, the command `Late` is an ordinary command:
  // the timer of the wait that armed it was disarmed when the run left it,
  // so no firing of it runs (see the timers on a backend).
  assert decide(answered(), Late)
    == Accept([MovedToWait("answered", hour(), LateAnswer)], [
      canton.arm(hour(), LateAnswer),
    ])
}

// Staying.

pub fn a_stay_keeps_the_wait_and_lets_its_deadline_run_on_test() {
  assert decide(open(), Nudge) == Accept([], [own("nudged")])
}

pub fn a_stay_the_deadline_caused_arms_it_again_test() {
  assert decide(Run("touched", Waiting(hour(), Late)), Late)
    == Accept([], [own("again"), canton.arm(hour(), Late)])
}

pub fn a_stay_before_the_first_move_stays_not_started_test() {
  assert decide(workflow.not_started(flow()), Nudge) == Accept([], [])
}

// The codec of a run.

fn texts() -> contract.Codec(String) {
  contract.Codec(encode: fn(text) { text }, decode: Ok)
}

fn commands() -> contract.Codec(Command) {
  contract.Codec(
    encode: fn(command) {
      case command {
        Late -> "late"
        LateAnswer -> "late-answer"
        Answer(text) -> "answer:" <> text
        _ -> "other"
      }
    },
    decode: fn(text) {
      case text {
        "late" -> Ok(Late)
        "late-answer" -> Ok(LateAnswer)
        "answer:" <> text -> Ok(Answer(text))
        _ -> Error(contract.DecodeError("not a command: " <> text))
      }
    },
  )
}

pub fn a_run_codec_reads_back_every_run_it_writes_test() {
  let codec = workflow.run_codec(state: texts(), command: commands())
  list.each(
    [
      Run("new", NotStarted),
      Run("open", Waiting(hour(), Late)),
      // Text that looks like the codec's own separators.
      Run("a:b|3:c", Waiting(duration.milliseconds(1500), Answer("x|1:y"))),
      Run("", Ended),
    ],
    fn(run) {
      assert codec.decode(codec.encode(run)) == Ok(run)
    },
  )
}

pub fn a_run_codec_refuses_what_it_did_not_write_test() {
  let codec = workflow.run_codec(state: texts(), command: commands())
  let assert Error(_) = codec.decode("")
  let assert Error(_) = codec.decode("waiting|nonsense")
  // A run whose timeout the command codec does not read.
  let written =
    codec.encode(Run("open", Waiting(hour(), Late)))
    |> string.replace("late", "lame")
  let assert Error(_) = codec.decode(written)
  Nil
}
