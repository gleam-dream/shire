//// A workflow's lifted functions, compared as `Decision` and `Reaction` values with
//// no backend: the timers follow the run's deadlines by difference. A
//// deadline new or moved is armed, one dropped is disarmed, one declared
//// again unchanged moves nothing (so a change of state never moves a
//// deadline, and a fired one is not armed again), one the move's own
//// effects touch is armed again after them, and the workflow's own
//// effects pass through before the deadlines'. A command answered at rest
//// after which the run waits owes its answer; one answered now is answered
//// in its turn, wherever the run then stands, its move and effects the
//// same; a move from a wait to a rest settles every answer owed, last.

import canton.{type Decision, type Reaction, Accept, Owe, Reaction, Refuse}
import canton/contract
import canton/workflow.{
  type Answering, type Moved, type Run, AnswerAtRest, AnswerNow, Keep,
  MovedToRest, MovedToWait, Rest, Resting, Run, Wait, Waiting,
}
import gleam/list
import gleam/order
import gleam/result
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
  /// Keeps the run as it stands, in the same state, with an effect of its
  /// own.
  Nudge
  /// Keeps the run as it stands, in a new state.
  Mark
  /// Keeps the run as it stands, in a new state, disarming its deadline
  /// itself.
  Fiddle
  /// Answered now: the same wait again, with an effect of its own.
  Miss
  /// Answered now: another state, on the same deadline.
  Peek
  /// Answered now: the deadline moved earlier.
  Hurry
  /// Answered now: keeps the run as it stands, in the same state.
  Glance
  /// Answered now: keeps the run as it stands, in a new state.
  Note
  /// Answered now: closes, as `Close` does.
  CloseNow
}

type Timer {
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

fn own(text: String) -> canton.Effect(Timer) {
  canton.arm(at: at(5), timer: Remind(text))
}

fn late() -> workflow.Deadlines(Timer) {
  workflow.deadline(at: due(), fires: Late)
}

fn late_answer() -> workflow.Deadlines(Timer) {
  workflow.deadline(at: at(120), fires: LateAnswer)
}

fn decide_open(
  state: String,
  now: Timestamp,
  command: Command,
) -> Result(Answering(String, Timer), String) {
  case state, command {
    "open", Miss ->
      Ok(AnswerNow(Wait("open", until: late(), effects: [own("missed")])))
    "open", Peek -> Ok(AnswerNow(Wait("peeked", until: late(), effects: [])))
    "open", Hurry ->
      Ok(
        AnswerNow(
          Wait(
            "open",
            until: workflow.deadline(at: at(30), fires: Late),
            effects: [],
          ),
        ),
      )
    "open", Glance -> Ok(AnswerNow(Keep("open", [])))
    _, Note -> Ok(AnswerNow(Keep(state <> " noted", [])))
    "open", CloseNow -> Ok(AnswerNow(Rest("closed", [own("closed")])))
    _, _ -> rules(state, now, command) |> result.map(AnswerAtRest)
  }
}

/// The rules of the commands answered when the run next rests.
fn rules(
  state: String,
  now: Timestamp,
  command: Command,
) -> Result(workflow.Next(String, Timer), String) {
  case state, command {
    "new", Open -> Ok(Wait("open", until: late(), effects: [own("opened")]))
    "new", Nudge -> Ok(Keep("new", []))
    "open", Nudge -> Ok(Keep("open", [own("nudged")]))
    "open", Fiddle -> Ok(Keep("fiddled", [canton.disarm(Late)]))
    _, Mark -> Ok(Keep(state <> " marked", []))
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
      Ok(Rest("closed", [canton.arm(at: due(), timer: Late)]))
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

fn fire(
  state: String,
  now: Timestamp,
  timer: Timer,
) -> Result(workflow.Next(String, Timer), String) {
  case state, timer {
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
    // The deadline fired, and the run keeps it in a new state.
    "open marked", Late -> Ok(Keep("open marked, late", []))
    _, _ -> Ok(Keep(state, []))
  }
}

fn decide(
  run: Run(String, Timer),
  command: Command,
) -> Decision(Moved(String, Timer), Timer, String) {
  workflow.deciding(decide_open)(run, now(), command)
}

fn decide_at(
  run: Run(String, Timer),
  now: Timestamp,
  command: Command,
) -> Decision(Moved(String, Timer), Timer, String) {
  workflow.deciding(decide_open)(run, now, command)
}

fn react(
  run: Run(String, Timer),
  timer: Timer,
) -> Reaction(Moved(String, Timer), Timer) {
  workflow.reacting(fire)(run, at(70), timer)
}

fn open() -> Run(String, Timer) {
  Run("open", Waiting(late()))
}

fn answered() -> Run(String, Timer) {
  Run("answered", Waiting(late_answer()))
}

pub fn a_signal_the_run_cannot_take_is_set_aside_and_moves_nothing_test() {
  assert react(Run("closed", Resting), Remind("late"))
    == canton.SetAside("a reminder once closed: late")
}

pub fn a_run_starts_with_the_initial_state_resting_test() {
  assert fresh() == Run("new", Resting)
}

pub fn a_run_is_born_knowing_its_partition_test() {
  let born =
    workflow.resting(fn(partition) {
      "new in " <> contract.partition_text(partition)
    })
  assert born(contract.partition("p1")) == Run("new in p1", Resting)
}

/// A run of a partition no turn wrote.
fn fresh() -> Run(String, Timer) {
  workflow.resting(fn(_) { "new" })(contract.partition("p"))
}

pub fn entering_a_wait_arms_its_deadline_after_the_own_effects_test() {
  assert decide(fresh(), Open)
    == Owe([MovedToWait("open", late())], [
      own("opened"),
      canton.arm(at: due(), timer: Late),
    ])
}

pub fn moving_to_another_wait_disarms_the_old_deadline_and_arms_the_new_test() {
  assert decide(open(), Answer("yes"))
    == Owe([MovedToWait("answered", late_answer())], [
      own("yes"),
      canton.disarm(Late),
      canton.arm(at: at(120), timer: LateAnswer),
    ])
}

pub fn a_change_of_state_never_moves_a_deadline_test() {
  assert decide(open(), Touch) == Owe([MovedToWait("touched", late())], [])
}

pub fn a_deadline_named_at_another_instant_is_armed_again_test() {
  let later = workflow.deadline(at: at(90), fires: Late)
  assert decide(open(), Postpone)
    == Owe([MovedToWait("open", later)], [
      canton.arm(at: at(90), timer: Late),
    ])
}

pub fn a_deadline_added_is_armed_and_the_one_kept_is_not_test() {
  let both = workflow.also(late(), at: at(120), fires: LateAnswer)
  assert decide(open(), Both)
    == Owe([MovedToWait("both", both)], [
      canton.arm(at: at(120), timer: LateAnswer),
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
      canton.arm(at: at(130), timer: Late),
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
      canton.arm(at: due(), timer: Late),
    ])
  // Or stays as it rests.
  assert react(Run("gave up", Resting), Late) == Reaction([], [])
}

pub fn a_resting_run_may_take_a_command_and_wait_again_test() {
  assert decide(Run("closed", Resting), Open)
    == Owe([MovedToWait("open", late())], [
      canton.arm(at: due(), timer: Late),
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
    == Owe([], [canton.disarm(Late), canton.arm(at: due(), timer: Late)])
}

pub fn the_deadline_wins_over_own_effects_on_the_wait_it_leaves_test() {
  assert decide(open(), CloseAndArm)
    == Accept([MovedToRest("closed")], [
      canton.arm(at: due(), timer: Late),
      canton.disarm(Late),
      canton.settle_all(),
    ])
}

pub fn evolve_gives_the_run_the_move_test() {
  assert workflow.evolve(open(), MovedToRest("closed"))
    == Run("closed", Resting)
  assert workflow.evolve(fresh(), MovedToWait("answered", late_answer()))
    == answered()
}

// Keeping.

pub fn a_keep_in_the_same_state_records_no_change_test() {
  assert decide(open(), Nudge) == Owe([], [own("nudged")])
}

pub fn a_keep_before_the_first_move_stays_resting_test() {
  assert decide(fresh(), Nudge) == Accept([], [])
}

pub fn a_keep_in_a_new_state_waits_on_the_same_deadlines_test() {
  assert decide(open(), Mark) == Owe([MovedToWait("open marked", late())], [])
}

pub fn a_keep_moves_as_the_same_wait_declared_again_in_its_state_test() {
  let kept = fn(_, _, _) { Ok(AnswerAtRest(Keep("touched", []))) }
  let declared = fn(_, _, _) {
    Ok(AnswerAtRest(Wait("touched", until: late(), effects: [])))
  }
  assert workflow.deciding(kept)(open(), now(), Open)
    == workflow.deciding(declared)(open(), now(), Open)
  assert workflow.deciding(kept)(open(), now(), Open) == decide(open(), Touch)
}

pub fn a_keep_on_several_deadlines_arms_none_of_them_test() {
  let both = workflow.also(late(), at: at(120), fires: LateAnswer)
  assert decide(Run("both", Waiting(both)), Mark)
    == Owe([MovedToWait("both marked", both)], [])
}

pub fn a_keep_on_a_resting_run_stays_resting_and_settles_nothing_test() {
  assert decide(Run("closed", Resting), Mark)
    == Accept([MovedToRest("closed marked")], [])
}

pub fn a_keep_after_its_deadline_fired_leaves_it_spent_test() {
  assert react(Run("open marked", Waiting(late())), Late)
    == Reaction([MovedToWait("open marked, late", late())], [])
}

pub fn a_keep_whose_own_effects_touch_a_deadline_is_followed_by_it_test() {
  assert decide(open(), Fiddle)
    == Owe([MovedToWait("fiddled", late())], [
      canton.disarm(Late),
      canton.arm(at: due(), timer: Late),
    ])
}

// Answering now.

pub fn a_command_answered_now_keeps_the_wait_and_its_deadline_test() {
  assert decide(open(), Miss) == Accept([], [own("missed")])
}

pub fn a_command_answered_now_may_change_the_state_on_the_same_deadline_test() {
  assert decide(open(), Peek) == Accept([MovedToWait("peeked", late())], [])
}

pub fn a_command_answered_now_may_move_the_deadline_test() {
  assert decide(open(), Hurry)
    == Accept(
      [MovedToWait("open", workflow.deadline(at: at(30), fires: Late))],
      [
        canton.arm(at: at(30), timer: Late),
      ],
    )
}

pub fn a_keep_answered_now_in_the_same_state_moves_nothing_test() {
  assert decide(open(), Glance) == Accept([], [])
}

pub fn a_keep_answered_now_in_a_new_state_is_answered_and_still_waits_test() {
  assert decide(open(), Note) == Accept([MovedToWait("open noted", late())], [])
}

pub fn a_keep_answered_now_on_a_resting_run_stays_resting_test() {
  assert decide(Run("closed", Resting), Note)
    == Accept([MovedToRest("closed noted")], [])
}

pub fn a_command_answered_now_that_rests_settles_as_one_answered_at_rest_test() {
  assert decide(open(), CloseNow) == decide(open(), Close)
  assert decide(open(), CloseNow)
    == Accept([MovedToRest("closed")], [
      own("closed"),
      canton.disarm(Late),
      canton.settle_all(),
    ])
}

// The codec of a run.

fn texts() -> contract.Codec(String) {
  contract.Codec(encode: fn(text) { text }, decode: Ok)
}

fn timers() -> contract.Codec(Timer) {
  contract.Codec(
    encode: fn(timer) {
      case timer {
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
        _ -> Error(contract.DecodeError("not a timer: " <> text))
      }
    },
  )
}

pub fn a_run_codec_reads_back_every_run_it_writes_test() {
  let codec = workflow.run_codec(state: texts(), timer: timers())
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
  let codec = workflow.run_codec(state: texts(), timer: timers())
  let assert Error(_) = codec.decode("")
  let assert Error(_) = codec.decode("waiting|nonsense")
  // A run whose deadline the timer codec does not read.
  let written = codec.encode(open()) |> string.replace("late", "lame")
  let assert Error(_) = codec.decode(written)
  // A wait without a deadline.
  let assert Error(_) = codec.decode("waiting|0|4:open")
  Nil
}
