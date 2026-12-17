//// A workflow's lifted functions, compared as `Decision` and `Reaction`
//// values with no backend: a move's change is the state it leaves the run
//// in, if it is another; its own effects pass through, but for any arming
//// or disarming, and where the run stands comes last, for its turn to make
//// into its timers' changes against the partition's timers (what those
//// changes are is proven on every backend, in the conformance scenarios
//// `workflow_timers`, `deadline`, `workflow_rest` and `workflow_answer`).
//// A command answered at rest is owed, unless its turn leaves nothing
//// armed; one answered now is answered in its turn, its move and effects
//// the same.

import canton.{Accept, Owe, Reaction, Refuse}
import canton/contract
import canton/internal/effect
import canton/workflow.{AnswerAtRest, AnswerNow, Keep, Rest, Wait}
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/order
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

type Command {
  Open
  /// Declares the same wait again, in the same state.
  Poke
  /// Moves to another state, on the same deadline.
  Touch
  /// Waits on a second deadline as well.
  Both
  /// The same wait, arming and disarming timers itself.
  Meddle
  Close
  /// Refused after the deadline.
  Ship
  Bad
  /// Keeps the run as it stands, in the same state, with an effect of its
  /// own.
  Nudge
  /// Keeps the run as it stands, in a new state.
  Mark
  /// Answered now: another state, on the same deadline.
  Peek
  /// Answered now: closes, as `Close` does.
  CloseNow
}

type Timer {
  /// The deadline of the wait "open".
  Late
  /// A second deadline.
  LateAnswer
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

/// An effect of the workflow's own, neither an arming nor a disarming.
fn own(text: String) -> canton.Effect(Timer) {
  canton.announce(
    contract.topic(of: contract.name("flow"), kind: "noted", codec: texts()),
    text,
  )
}

fn late() -> workflow.Deadlines(Timer) {
  workflow.deadline(at: due(), fires: Late)
}

/// Where a move leaves the run, last of its effects.
fn waits_on(deadlines: List(#(Timer, Timestamp))) -> canton.Effect(Timer) {
  canton.effect_of(effect.Stand(effect.WaitsOn(deadlines)))
}

fn rests() -> canton.Effect(Timer) {
  canton.effect_of(effect.Stand(effect.Rests))
}

fn keeps() -> canton.Effect(Timer) {
  canton.effect_of(effect.Stand(effect.Keeps))
}

fn decide_open(
  state: String,
  now: Timestamp,
  command: Command,
) -> Result(workflow.Answering(String, Timer), String) {
  case state, command {
    "open", Peek -> Ok(AnswerNow(Wait("peeked", until: late(), effects: [])))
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
    "open", Nudge -> Ok(Keep("open", [own("nudged")]))
    _, Mark -> Ok(Keep(state <> " marked", []))
    "open", Poke -> Ok(Wait("open", until: late(), effects: []))
    "open", Touch -> Ok(Wait("touched", until: late(), effects: []))
    "open", Both ->
      Ok(
        Wait(
          "both",
          until: workflow.also(late(), at: at(120), fires: LateAnswer),
          effects: [],
        ),
      )
    "open", Meddle ->
      Ok(
        Wait("open", until: late(), effects: [
          canton.disarm(Late),
          own("meddled"),
          canton.arm(at: at(5), timer: LateAnswer),
        ]),
      )
    "open", Close -> Ok(Rest("closed", [own("closed")]))
    "open", Ship ->
      case timestamp.compare(now, due()) {
        order.Gt -> Error("too late")
        _ -> Ok(Rest("shipped", []))
      }
    _, Bad -> Error("bad")
    _, _ -> Error("unexpected")
  }
}

fn fire(
  state: String,
  _now: Timestamp,
  timer: Timer,
) -> Result(workflow.Next(String, Timer), String) {
  case state, timer {
    // The deadline fired, and the run declares it again unchanged.
    "open", Late -> Ok(Wait("open", until: late(), effects: [own("late")]))
    "closed", _ -> Error("a deadline once closed")
    _, _ -> Ok(Keep(state, []))
  }
}

fn decide(state: String, command: Command) {
  workflow.deciding(decide_open)(state, now(), command)
}

pub fn a_signal_the_run_cannot_take_is_set_aside_and_moves_nothing_test() {
  assert workflow.reacting(fire)("closed", at(70), Late)
    == canton.SetAside("a deadline once closed")
}

pub fn entering_a_wait_says_so_after_the_own_effects_test() {
  assert decide("new", Open)
    == Owe(["open"], [own("opened"), waits_on([#(Late, due())])])
}

pub fn a_change_of_state_records_the_state_on_the_same_deadline_test() {
  assert decide("open", Touch) == Owe(["touched"], [waits_on([#(Late, due())])])
}

pub fn several_deadlines_stand_the_earliest_first_test() {
  assert decide("open", Both)
    == Owe(["both"], [waits_on([#(Late, due()), #(LateAnswer, at(120))])])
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

pub fn an_instant_is_kept_to_the_microsecond_test() {
  let fine = timestamp.from_unix_seconds_and_nanoseconds(7, 123_456_789)
  let kept = timestamp.from_unix_seconds_and_nanoseconds(7, 123_456_000)
  assert workflow.deadlines(workflow.deadline(at: fine, fires: Late))
    == [workflow.Deadline(kept, Late)]
  assert workflow.deadline(at: kept, fires: Late)
    |> workflow.also(at: fine, fires: LateAnswer)
    == workflow.deadline(at: kept, fires: Late)
    |> workflow.also(at: kept, fires: LateAnswer)
}

pub fn resting_says_so_after_the_own_effects_test() {
  assert decide("open", Close) == Owe(["closed"], [own("closed"), rests()])
}

pub fn declaring_the_same_wait_again_changes_no_state_test() {
  assert decide("open", Poke) == Owe([], [waits_on([#(Late, due())])])
}

pub fn a_fired_deadline_declared_again_says_the_same_wait_test() {
  assert workflow.reacting(fire)("open", at(70), Late)
    == Reaction([], [own("late"), waits_on([#(Late, due())])])
}

pub fn a_refused_command_moves_nothing_test() {
  assert decide("open", Bad) == Refuse("bad")
}

pub fn a_late_command_is_refused_by_its_time_test() {
  assert workflow.deciding(decide_open)("open", at(60), Ship)
    == Owe(["shipped"], [rests()])
  assert workflow.deciding(decide_open)("open", at(61), Ship)
    == Refuse("too late")
}

pub fn own_arming_and_disarming_are_left_to_where_the_run_stands_test() {
  assert decide("open", Meddle)
    == Owe([], [own("meddled"), waits_on([#(Late, due())])])
}

pub fn evolve_gives_the_run_the_state_it_moved_to_test() {
  assert workflow.evolve("open", "closed") == "closed"
}

// Keeping.

pub fn a_keep_in_the_same_state_records_no_change_test() {
  assert decide("open", Nudge) == Owe([], [own("nudged"), keeps()])
}

pub fn a_keep_in_a_new_state_records_the_state_test() {
  assert decide("open", Mark) == Owe(["open marked"], [keeps()])
  assert workflow.reacting(fire)("open marked", at(70), Late)
    == Reaction([], [keeps()])
}

// Answering now.

pub fn a_command_answered_now_is_accepted_wherever_the_run_stands_test() {
  assert decide("open", Peek)
    == Accept(["peeked"], [waits_on([#(Late, due())])])
  assert decide("open", CloseNow)
    == Accept(["closed"], [own("closed"), rests()])
}

pub fn answering_now_changes_neither_the_move_nor_its_effects_test() {
  let assert Accept(now_changes, now_effects) = decide("open", CloseNow)
  let assert Owe(rest_changes, rest_effects) = decide("open", Close)
  assert now_changes == rest_changes
  assert now_effects == rest_effects
}

// The runs stored before.

fn texts() -> contract.Codec(String) {
  contract.Codec(encode: fn(text) { text }, decode: Ok)
}

/// A run as the library stored it before: the state beside where it
/// stood, each field written with its length.
fn stored_before(
  state: String,
  deadlines: List(#(Int, Int, String)),
) -> String {
  let field = fn(text) {
    int.to_string(bit_array.byte_size(bit_array.from_string(text)))
    <> ":"
    <> text
  }
  case deadlines {
    [] -> "resting|" <> field(state)
    _ ->
      "waiting|"
      <> int.to_string(list.length(deadlines))
      <> "|"
      <> field(state)
      <> string.concat(
        list.map(deadlines, fn(one) {
          int.to_string(one.0)
          <> "|"
          <> int.to_string(one.1)
          <> "|"
          <> field(one.2)
        }),
      )
  }
}

pub fn a_state_codec_reads_the_runs_stored_before_as_their_state_test() {
  let codec = workflow.reading(state: texts())
  list.each(
    [
      #("new", []),
      #("open", [#(3600, 0, "late")]),
      #("both", [#(3600, 0, "late"), #(7200, 500, "late-answer")]),
      // Text that looks like the codec's own separators.
      #("a:b|3:c", [#(7, 1_500_000_000, "x|1:y")]),
      #("", []),
      #("ação", [#(1, 0, "é")]),
    ],
    fn(one) {
      assert codec.decode(stored_before(one.0, one.1)) == Ok(one.0)
    },
  )
}

pub fn a_state_codec_writes_and_reads_the_state_alone_test() {
  let codec = workflow.reading(state: texts())
  list.each(["new", "open", "resting|", "waiting|0|4:open", ""], fn(state) {
    assert codec.encode(state) == state
    assert codec.decode(codec.encode(state)) == Ok(state)
  })
}

pub fn a_state_codec_refuses_what_its_state_codec_refuses_test() {
  let numbers =
    contract.Codec(encode: int.to_string, decode: fn(text) {
      int.parse(text)
      |> result.replace_error(contract.DecodeError("not a number: " <> text))
    })
  let codec = workflow.reading(state: numbers)
  assert codec.decode("12") == Ok(12)
  assert codec.decode(stored_before("12", [#(1, 0, "late")])) == Ok(12)
  let assert Error(_) = codec.decode(stored_before("twelve", []))
  let assert Error(_) = codec.decode("waiting|nonsense")
  Nil
}
