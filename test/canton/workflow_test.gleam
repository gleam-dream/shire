//// A workflow's decider, compared as `Decision` and `Reaction` values with
//// no backend: the timers follow the run's deadlines by difference. A
//// deadline new or moved is armed, one dropped is disarmed, one declared
//// again unchanged moves nothing (so a change of state never moves a
//// deadline, and a fired one is not armed again), one the move's own
//// effects touch is armed again after them, and the workflow's own
//// effects pass through before the deadlines'. A command after which the
//// run waits owes its answer; a move from a wait to a rest settles every
//// answer owed, last.

import canton.{type Decision, type Reaction, Accept, Owe, Reaction, Refuse}
import canton/contract
import canton/workflow.{
  type Moved, type Run, MovedToRest, MovedToWait, Rest, Resting, Run, Stay, Wait,
  Waiting, Workflow,
}
import gleam/list
import gleam/order
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

type Command {
  Open
  /// Declares the same wait again: no move.
  Poke
  /// Moves to another state, on the same deadline.
  Touch
  /// Moves the deadline to a later instant.
  Postpone
  /// Waits on a second deadline as well.
  Both
  /// Moves to another wait, on another deadline.
  Answer(text: String)
  /// The same wait, disarming its deadline itself.
  Meddle
  Close
  /// Closes, arming the deadline of the wait it leaves on its own.
  CloseAndArm
  /// Refused after the deadline.
  Ship
  Bad
  /// Stays as the run stands, with an effect of its own.
  Nudge
}

type Signal {
  /// The deadline of the wait "open".
  Late
  /// The deadline of the wait "answered".
  LateAnswer
  /// A timer of the workflow's own.
  Remind(text: String)
}

fn at(minutes: Int) -> Timestamp {
  timestamp.add(timestamp.from_unix_seconds(0), duration.minutes(minutes))
}

/// The time of the turns in these tests, before the deadline.
fn now() -> Timestamp {
  at(10)
}

/// The deadline of the wait "open".
fn due() -> Timestamp {
  at(60)
}

fn own(text: String) -> canton.Effect(Signal) {
  canton.arm(at: at(5), signal: Remind(text))
}

fn late() -> workflow.Deadlines(Signal) {
  workflow.deadline(at: due(), fires: Late)
}

fn late_answer() -> workflow.Deadlines(Signal) {
  workflow.deadline(at: at(120), fires: LateAnswer)
}

fn decide_open(
  state: String,
  now: Timestamp,
  command: Command,
) -> Result(workflow.Next(String, Signal), String) {
  case state, command {
    "new", Open -> Ok(Wait("open", until: late(), effects: [own("opened")]))
    "new", Nudge -> Ok(Stay([]))
    "open", Nudge -> Ok(Stay([own("nudged")]))
    "open", Poke -> Ok(Wait("open", until: late(), effects: []))
    "open", Touch -> Ok(Wait("touched", until: late(), effects: []))
    "open", Postpone ->
      Ok(
        Wait(
          "open",
          until: workflow.deadline(at: at(90), fires: Late),
          effects: [],
        ),
      )
    "open", Both ->
      Ok(
        Wait(
          "both",
          until: workflow.also(late(), at: at(120), fires: LateAnswer),
          effects: [],
        ),
      )
    "open", Meddle ->
      Ok(Wait("open", until: late(), effects: [canton.disarm(Late)]))
    "open", Answer(text) ->
      Ok(Wait("answered", until: late_answer(), effects: [own(text)]))
    "open", Close -> Ok(Rest("closed", [own("closed")]))
    "open", CloseAndArm ->
      Ok(Rest("closed", [canton.arm(at: due(), signal: Late)]))
    "open", Ship ->
      case timestamp.compare(now, due()) {
        order.Gt -> Error("too late")
        _ -> Ok(Rest("shipped", []))
      }
    "answered", Close -> Ok(Rest("closed", []))
    "closed", Open -> Ok(Wait("open", until: late(), effects: []))
    _, Bad -> Error("bad")
    _, _ -> Error("unexpected")
  }
}

fn react_to(
  state: String,
  now: Timestamp,
  signal: Signal,
) -> Result(workflow.Next(String, Signal), String) {
  case state, signal {
    // The deadline fired, and the run declares it again unchanged.
    "open", Late -> Ok(Wait("open", until: late(), effects: [own("late")]))
    // Waits again, from now.
    "touched", Late ->
      Ok(
        Wait(
          "touched",
          until: workflow.deadline(
            at: timestamp.add(now, duration.hours(1)),
            fires: Late,
          ),
          effects: [],
        ),
      )
    "answered", LateAnswer -> Ok(Rest("gave up", []))
    // A resting run corrected by what came late.
    "gave up", Remind("answer") -> Ok(Rest("answered late", []))
    // A resting run that waits again.
    "gave up", Remind("again") ->
      Ok(Wait("open", until: late(), effects: [own("again")]))
    // What the run cannot take: set aside for a person.
    "closed", Remind(text) -> Error("a reminder once closed: " <> text)
    _, _ -> Ok(Stay([]))
  }
}

fn flow() -> workflow.Workflow(String, Command, Signal, String) {
  Workflow(initial: "new", decide: decide_open, react: react_to)
}

fn decide(
  run: Run(String, Signal),
  command: Command,
) -> Decision(Signal, Moved(String, Signal), String) {
  workflow.decider(flow()).decide(run, now(), command)
}

fn decide_at(
  run: Run(String, Signal),
  now: Timestamp,
  command: Command,
) -> Decision(Signal, Moved(String, Signal), String) {
  workflow.decider(flow()).decide(run, now, command)
}

fn react(
  run: Run(String, Signal),
  signal: Signal,
) -> Reaction(Signal, Moved(String, Signal)) {
  workflow.decider(flow()).react(run, at(70), signal)
}

fn open() -> Run(String, Signal) {
  Run("open", Waiting(late()))
}

fn answered() -> Run(String, Signal) {
  Run("answered", Waiting(late_answer()))
}

pub fn a_signal_the_run_cannot_take_is_set_aside_and_moves_nothing_test() {
  assert react(Run("closed", Resting), Remind("late"))
    == canton.SetAside("a reminder once closed: late")
}

pub fn a_run_starts_with_the_initial_state_resting_test() {
  assert workflow.initial_run(flow()) == Run("new", Resting)
}

pub fn entering_a_wait_arms_its_deadline_after_the_own_effects_test() {
  assert decide(workflow.initial_run(flow()), Open)
    == Owe([MovedToWait("open", late())], [
      own("opened"),
      canton.arm(at: due(), signal: Late),
    ])
}

pub fn moving_to_another_wait_disarms_the_old_deadline_and_arms_the_new_test() {
  assert decide(open(), Answer("yes"))
    == Owe([MovedToWait("answered", late_answer())], [
      own("yes"),
      canton.disarm(Late),
      canton.arm(at: at(120), signal: LateAnswer),
    ])
}

pub fn a_change_of_state_never_moves_a_deadline_test() {
  assert decide(open(), Touch) == Owe([MovedToWait("touched", late())], [])
}

pub fn a_deadline_named_at_another_instant_is_armed_again_test() {
  let later = workflow.deadline(at: at(90), fires: Late)
  assert decide(open(), Postpone)
    == Owe([MovedToWait("open", later)], [
      canton.arm(at: at(90), signal: Late),
    ])
}

pub fn a_deadline_added_is_armed_and_the_one_kept_is_not_test() {
  let both = workflow.also(late(), at: at(120), fires: LateAnswer)
  assert decide(open(), Both)
    == Owe([MovedToWait("both", both)], [
      canton.arm(at: at(120), signal: LateAnswer),
    ])
}

pub fn the_same_deadlines_in_any_order_are_equal_test() {
  let one =
    workflow.deadline(at: at(1), fires: Late)
    |> workflow.also(at: at(2), fires: LateAnswer)
  let other =
    workflow.deadline(at: at(2), fires: LateAnswer)
    |> workflow.also(at: at(1), fires: Late)
  assert one == other
  assert workflow.deadlines(of: other)
    == [workflow.Deadline(at(1), Late), workflow.Deadline(at(2), LateAnswer)]
  // Naming a signal again replaces its instant.
  assert workflow.also(one, at: at(3), fires: Late)
    == workflow.deadline(at: at(2), fires: LateAnswer)
    |> workflow.also(at: at(3), fires: Late)
}

pub fn resting_disarms_the_deadline_test() {
  assert decide(open(), Close)
    == Accept([MovedToRest("closed")], [
      own("closed"),
      canton.disarm(Late),
      canton.settle_all(),
    ])
}

pub fn declaring_the_same_wait_again_moves_nothing_test() {
  assert decide(open(), Poke) == Owe([], [])
}

pub fn a_fired_deadline_declared_again_unchanged_is_not_armed_again_test() {
  assert react(open(), Late) == Reaction([], [own("late")])
}

pub fn a_run_waits_again_from_the_time_of_its_turn_test() {
  let again = workflow.deadline(at: at(130), fires: Late)
  assert react(Run("touched", Waiting(late())), Late)
    == Reaction([MovedToWait("touched", again)], [
      canton.arm(at: at(130), signal: Late),
    ])
}

pub fn a_refused_command_leaves_the_wait_and_its_deadline_test() {
  assert decide(open(), Bad) == Refuse("bad")
}

pub fn a_late_command_is_refused_by_its_time_test() {
  assert decide_at(open(), at(60), Ship)
    == Accept([MovedToRest("shipped")], [
      canton.disarm(Late),
      canton.settle_all(),
    ])
  assert decide_at(open(), at(61), Ship) == Refuse("too late")
}

pub fn a_resting_run_hears_every_signal_test() {
  // Corrected by what came late: rest to rest settles nothing.
  assert react(Run("gave up", Resting), Remind("answer"))
    == Reaction([MovedToRest("answered late")], [])
  // Waits again.
  assert react(Run("gave up", Resting), Remind("again"))
    == Reaction([MovedToWait("open", late())], [
      own("again"),
      canton.arm(at: due(), signal: Late),
    ])
  // Or stays as it rests.
  assert react(Run("gave up", Resting), Late) == Reaction([], [])
}

pub fn a_resting_run_may_take_a_command_and_wait_again_test() {
  assert decide(Run("closed", Resting), Open)
    == Owe([MovedToWait("open", late())], [
      canton.arm(at: due(), signal: Late),
    ])
}

pub fn a_deadline_reaction_moves_to_rest_test() {
  assert react(answered(), LateAnswer)
    == Reaction([MovedToRest("gave up")], [
      canton.disarm(LateAnswer),
      canton.settle_all(),
    ])
}

pub fn own_effects_that_touch_a_deadline_are_followed_by_it_test() {
  assert decide(open(), Meddle)
    == Owe([], [canton.disarm(Late), canton.arm(at: due(), signal: Late)])
}

pub fn the_deadline_wins_over_own_effects_on_the_wait_it_leaves_test() {
  assert decide(open(), CloseAndArm)
    == Accept([MovedToRest("closed")], [
      canton.arm(at: due(), signal: Late),
      canton.disarm(Late),
      canton.settle_all(),
    ])
}

pub fn evolve_gives_the_run_the_move_test() {
  let decider = workflow.decider(flow())
  assert decider.evolve(open(), MovedToRest("closed")) == Run("closed", Resting)
  assert decider.evolve(
      workflow.initial_run(flow()),
      MovedToWait("answered", late_answer()),
    )
    == answered()
}

// Staying.

pub fn a_stay_keeps_the_wait_and_lets_its_deadline_run_on_test() {
  assert decide(open(), Nudge) == Owe([], [own("nudged")])
}

pub fn a_stay_before_the_first_move_stays_resting_test() {
  assert decide(workflow.initial_run(flow()), Nudge) == Accept([], [])
}

// The codec of a run.

fn texts() -> contract.Codec(String) {
  contract.Codec(encode: fn(text) { text }, decode: Ok)
}

fn signals() -> contract.Codec(Signal) {
  contract.Codec(
    encode: fn(signal) {
      case signal {
        Late -> "late"
        LateAnswer -> "late-answer"
        Remind(text) -> "remind:" <> text
      }
    },
    decode: fn(text) {
      case text {
        "late" -> Ok(Late)
        "late-answer" -> Ok(LateAnswer)
        "remind:" <> text -> Ok(Remind(text))
        _ -> Error(contract.DecodeError("not a signal: " <> text))
      }
    },
  )
}

pub fn a_run_codec_reads_back_every_run_it_writes_test() {
  let codec = workflow.run_codec(state: texts(), signal: signals())
  let fraction =
    timestamp.add(timestamp.from_unix_seconds(7), duration.milliseconds(1500))
  list.each(
    [
      Run("new", Resting),
      open(),
      Run(
        "both",
        Waiting(workflow.also(late(), at: at(120), fires: LateAnswer)),
      ),
      // Text that looks like the codec's own separators, and an instant
      // between seconds.
      Run(
        "a:b|3:c",
        Waiting(workflow.deadline(at: fraction, fires: Remind("x|1:y"))),
      ),
      Run("", Resting),
    ],
    fn(run) {
      assert codec.decode(codec.encode(run)) == Ok(run)
    },
  )
}

pub fn a_run_codec_refuses_what_it_did_not_write_test() {
  let codec = workflow.run_codec(state: texts(), signal: signals())
  let assert Error(_) = codec.decode("")
  let assert Error(_) = codec.decode("waiting|nonsense")
  // A run whose deadline the signal codec does not read.
  let written = codec.encode(open()) |> string.replace("late", "lame")
  let assert Error(_) = codec.decode(written)
  // A wait without a deadline.
  let assert Error(_) = codec.decode("waiting|0|4:open")
  Nil
}
