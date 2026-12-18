//// A workflow's lifted functions, compared as `Decision` and `Reaction`
//// values with no backend: a move's change is the state it leaves the run
//// in, if it is another; its own effects pass through, and where the run
//// stands comes last, for its turn to make
//// into its timers' changes against the partition's timers (what those
//// changes are is proven on every backend, in the conformance scenarios
//// `workflow_timers`, `deadline`, `workflow_rest` and `workflow_answer`).
//// A command answered at rest is owed, unless its turn leaves nothing
//// armed; one answered now is answered in its turn, its move and effects
//// the same.

import gleam/order
import gleam/result
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire.{Accept, Owe, Reaction, Refuse}
import shire/contract
import shire/internal/effect
import shire/workflow.{AnswerAtRest, AnswerNow, Keep, Rest, Wait}

type Command {
  Open
  /// Declares the same wait again, in the same state.
  Poke
  /// Moves to another state, on the same deadline.
  Touch
  /// Waits on a second deadline as well.
  Both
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

/// An effect of the workflow's own, at any timer type: a move's effects
/// have none, the lifted move's the workflow's.
fn own(text: String) -> shire.Effect(timer) {
  shire.announce(
    contract.topic(of: contract.name("flow"), kind: "noted", codec: texts()),
    text,
  )
}

fn late() -> workflow.Deadlines(Timer) {
  workflow.deadline(at: due(), fires: Late)
}

/// Where a move leaves the run, last of its effects.
fn waits_on(deadlines: List(#(Timer, Timestamp))) -> shire.Effect(Timer) {
  shire.effect_of(effect.Stand(effect.WaitsOn(deadlines)))
}

fn rests() -> shire.Effect(Timer) {
  shire.effect_of(effect.Stand(effect.Rests))
}

fn keeps() -> shire.Effect(Timer) {
  shire.effect_of(effect.Stand(effect.Keeps))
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
    == shire.SetAside("a deadline once closed")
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

fn texts() -> contract.Codec(String) {
  contract.Codec(encode: fn(text) { text }, decode: Ok)
}

// Testing the rules as written.

/// An inbox of another state machine, its commands kept by their text.
fn tasks() -> contract.Inbox(String, Nil, Nil) {
  contract.inbox(of: contract.name("tasks"), commands: texts(), key: fn(task) {
    contract.partition(task)
  })
}

/// A rule whose effects tell and ask, as an author writes it.
fn start(task: String) -> workflow.Next(String, Timer) {
  Wait("started", until: late(), effects: [
    shire.tell(tasks(), task),
    shire.ask(tasks(), task <> "!"),
  ])
}

pub fn the_rules_effects_compare_with_the_same_effects_built_again_test() {
  assert start("a")
    == Wait("started", until: late(), effects: [
      shire.tell(tasks(), "a"),
      shire.ask(tasks(), "a!"),
    ])
  // Another command, or a tell for an ask, is another effect.
  assert start("a") != start("b")
  let assert Wait(effects: [told, asked], ..) = start("a")
  assert told != shire.ask(tasks(), "a")
  assert asked != shire.tell(tasks(), "a!")
}
