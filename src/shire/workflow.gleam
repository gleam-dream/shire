//// A workflow: a state machine whose runs wait on deadlines or rest, defined
//// on the same builder as any state machine (`shire.state_machine`), through
//// the functions here. An author writes `decide`, from a state, the time and a
//// command to what comes `Next` and when the command is answered
//// (`Answering`), or a refusal; and a reaction, from a state, the time and
//// what was heard, or the timer of a deadline that fired, to what comes next,
//// or the reason the run cannot take it, which sets it aside for a person
//// (`shire.SetAside`). `deciding` lifts the first for `shire.accepts`,
//// `reacting` the second for `shire.hears` and `shire.timers`; `evolve` is the
//// state machine's `evolve`. A run's storage keeps its state, and nothing
//// else:
////
//// ```gleam
//// shire.state_machine(
////   named: contract.inbox_name(inbox()),
////   storage: storage.document(codec: states(), initial: fn(_) { New }),
////   evolve: workflow.evolve,
//// )
//// |> shire.accepts(inbox(), decide: workflow.deciding(decide))
//// |> shire.hears([...], react: workflow.reacting(react))
//// |> shire.timers(codec: timers(), fire: workflow.reacting(fire))
//// ```
////
//// Each sees every input in every state: a run that rests still hears a
//// late answer, and may correct its record or wait again. There is no
//// second runtime. A workflow that never waits declares no timers.
////
//// ## Waiting and resting
////
//// A run **waits** on a non-empty set of deadlines (`Wait`), each an
//// instant and the timer it fires, or **rests** (`Rest`): it wants
//// nothing, and nothing of it is armed. A wait cannot be built without a
//// deadline. One timer is one deadline: naming a timer again in a set
//// replaces its instant. A `Keep` keeps the run's timers as they stand, in
//// the state it names. Every move names the state it leaves the run in; a
//// `Keep` in the state the run was in changes nothing.
////
//// ## The deadlines
////
//// A run's deadlines are its partition's timers (`shire.arm`), and
//// nothing else keeps them: a run rests exactly when nothing of it is
//// armed, and what it waits on is what `system.read` lists armed. The
//// library reads the partition's timers in the move's turn and keeps them
//// as the move says, after the move's own effects:
////
//// - A deadline is its timer at its instant. One declared at the instant
////   its timer holds, armed or fired, is no change: a change of state
////   never moves a deadline, and a deadline that fired is spent, so
////   declared again unchanged, by this turn or a later one, it never fires
////   again. To wait again on the same timer, name a new instant.
//// - A deadline new, or at another instant, is armed; a timer the move
////   does not declare is disarmed, and its spent instant forgotten, so a
////   deadline dropped and declared again later is armed again.
//// - A move's own effects cannot arm or disarm (`Next`): where the run
////   stands decides every one of its timers, so its timers end as the
////   move says.
//// - An earlier instance of a deadline never fires: a deadline moved or
////   dropped is armed anew or disarmed in the move's own commit, and a
////   timer fires only if its instance is still the armed one.
////
//// An instant is kept to the microsecond, the finest a backend keeps, so
//// that a deadline reads back as it was declared.
////
//// A late command is refused by its time, not by a timer: `decide` is
//// given the turn's instant and the run's state, never its deadlines, so
//// a state that must refuse late commands carries the instant its rules
//// compare the turn's with.
////
//// ## Answers
////
//// The rules say when each command is answered. One answered now
//// (`AnswerNow`) is answered in its turn, wherever the run then stands: a
//// run that waits answers it and keeps waiting, its deadlines as the move
//// says. One answered at rest (`AnswerAtRest`) is answered in its turn if
//// the run then rests, and is owed (`shire.Owe`) until the run next rests
//// if it waits. Either way the answer is the state machine's `answer` of the
//// state after the move, and the move and its effects are the same.
//// Every move that leaves the run with nothing armed, by `decide` or by a
//// reaction, a deadline's firing among them, settles every answer the
//// partition owes (`shire.settle_all`), after the move's own effects and
//// the deadlines'; an answer given in its turn is never owed, so no rest
//// settles it again. A refused command is answered in its turn; a tell
//// owes nobody.
////
//// So a run owes only while something of it is armed, and an app need
//// not check it. One person's act is the exception: a deadline whose
//// firing was set aside stays armed until a person skips it, and a skip of
//// the last one leaves what the run owes with nothing armed until its next
//// move; `system.reconcile` lists the skip and the answers owed, and
//// reports no violation.
////
//// ## Testing the rules
////
//// Test the rules as written, before they are lifted: their `Next` and
//// `Answering` are values, and so are their effects, which compare with
//// `==` against the same effects built with `shire.announce`, `shire.tell`,
//// `shire.ask` or `shire.call`. `deciding` and `reacting` add where the run
//// stands to the effects, which only the library builds and its own tests
//// check. Whether an answer at rest is given in its turn is the run's
//// timers' to say: a `Rest` is, a `Wait` or a `Keep` is if the turn finds
//// nothing armed after it (a `Keep` of a run that rests, a `Wait` on
//// deadlines all spent). Test that through a system, where `system.send`
//// answers `Applied` or `Owed`; a simulation fails a run that ends with an
//// answer owed it did not expect.
////
//// ## Composing
////
//// Workflows compose by asking. A parent run asks a child in a move's
//// effects (`shire.ask`) and hears its answer (`shire.on_answer`); a child
//// that answers at rest owes the ask while it waits, and the move that
//// rests it answers. The parent hears the answer in a turn of its own, in
//// the partition that asked. Fan-out is several asks in one move; the
//// join is the parent's rules keeping the run waiting (`Keep`) until the
//// last answer arrives, and resting it then.
////
//// A parent whose deadline fires before every child answered moves by its
//// timer's rule; if that rests it, its caller is answered then, once. The
//// children are not stopped: each still owes the parent, and answers when
//// it rests, by a command or its own deadline. The parent hears such a
//// late answer by its rules: keeping, correcting or waiting again never
//// answers its caller twice, and an answer it cannot take is set aside
//// for a person, listed apart as parked by `system.reconcile`.

import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import gleam/time/timestamp.{type Timestamp}
import shire.{
  type Decision, type Effect, type NoTimer, type Reaction, Accept, Owe, Reaction,
  Refuse, SetAside,
}
import shire/internal/effect

/// What a decision moves a run to, with its own effects. A move's effects
/// cannot arm or disarm a timer, because what a run waits on is said in
/// `until:` alone: they have the timer type `NoTimer`, so the compiler
/// reports `shire.arm` or `shire.disarm` there as an effect of the wrong
/// timer type.
pub type Next(state, timer) {
  /// Wait in `state` for the deadlines `until`: each fires its timer at
  /// its instant, unless a later move drops it or names another instant.
  Wait(state: state, until: Deadlines(timer), effects: List(Effect(NoTimer)))
  /// Rest in `state`: want nothing, with nothing armed.
  Rest(state: state, effects: List(Effect(NoTimer)))
  /// Keep in `state` the run's timers as they stand: waiting on the same
  /// deadlines, or resting. In the state it was in, nothing changes.
  Keep(state: state, effects: List(Effect(NoTimer)))
}

/// What a decision moves a run to, and when its command is answered.
pub type Answering(state, timer) {
  /// In this turn, wherever the run then stands.
  AnswerNow(next: Next(state, timer))
  /// When the run next rests: in this turn if it rests now, owed until
  /// then if it waits.
  AnswerAtRest(next: Next(state, timer))
}

/// One deadline: the instant `at`, by the backend's clock, and the timer
/// that fires then.
pub type Deadline(timer) {
  Deadline(at: Timestamp, fires: timer)
}

/// A set of deadlines that is never empty, one per timer: what a wait
/// waits on. Two sets with the same deadlines are equal, whatever order
/// they were named in.
pub opaque type Deadlines(timer) {
  Deadlines(by_timer: Dict(timer, Timestamp))
}

/// The set of one deadline: `fires` at `at`, to the microsecond.
pub fn deadline(at at: Timestamp, fires fires: timer) -> Deadlines(timer) {
  Deadlines(dict.from_list([#(fires, microseconds(at))]))
}

/// The set with one deadline more: `fires` at `at`, to the microsecond. A
/// timer the set names already is now due at `at`.
pub fn also(
  deadlines: Deadlines(timer),
  at at: Timestamp,
  fires fires: timer,
) -> Deadlines(timer) {
  Deadlines(dict.insert(deadlines.by_timer, fires, microseconds(at)))
}

/// The deadlines of a set, the earliest first.
pub fn deadlines(of deadlines: Deadlines(timer)) -> List(Deadline(timer)) {
  dict.to_list(deadlines.by_timer)
  |> list.map(fn(one) { Deadline(at: one.1, fires: one.0) })
  |> list.sort(fn(a, b) { timestamp.compare(a.at, b.at) })
}

/// An instant to the whole microsecond at or before it.
fn microseconds(at: Timestamp) -> Timestamp {
  let #(seconds, nanoseconds) = timestamp.to_unix_seconds_and_nanoseconds(at)
  timestamp.from_unix_seconds_and_nanoseconds(
    seconds,
    nanoseconds - nanoseconds % 1000,
  )
}

/// A workflow as a complete definition: its states, which are also its
/// changes, the command it accepts (`shire.NoCommand` for one that only
/// listens), the timers its deadlines fire (`shire.NoTimer` for one that
/// never waits), what it answers and what it refuses.
pub type Defined(state, command, timer, answer, refusal) =
  shire.Defined(state, state, command, timer, answer, refusal)

/// A workflow's `evolve`: its one change is the state a move leaves the
/// run in.
pub fn evolve(_state: state, moved: state) -> state {
  moved
}

/// A workflow's `decide`, for `shire.accepts`: from a state, the time and
/// a command to what comes `Next` and when the command is answered, or a
/// refusal. A command answered now is accepted (`shire.Accept`); one
/// answered at rest is owed (`shire.Owe`), and answered in its own turn
/// when the move leaves nothing armed.
pub fn deciding(
  decide: fn(state, Timestamp, command) ->
    Result(Answering(state, timer), refusal),
) -> fn(state, Timestamp, command) -> Decision(state, timer, refusal) {
  fn(state, at, command) {
    case decide(state, at, command) {
      Error(refusal) -> Refuse(refusal)
      Ok(AnswerNow(next)) -> {
        let #(changes, effects) = moved(state, next)
        Accept(changes, effects)
      }
      Ok(AnswerAtRest(next)) -> {
        let #(changes, effects) = moved(state, next)
        Owe(changes, effects)
      }
    }
  }
}

/// A workflow's reaction, for `shire.hears` and `shire.timers` alike:
/// from a state, the time and what was heard, or the timer of a deadline
/// that fired, to what comes `Next`, or the reason the run cannot take it,
/// which sets it aside for a person (`shire.SetAside`).
pub fn reacting(
  react: fn(state, Timestamp, input) -> Result(Next(state, timer), String),
) -> fn(state, Timestamp, input) -> Reaction(state, timer) {
  fn(state, at, input) {
    case react(state, at, input) {
      Error(because) -> SetAside(because)
      Ok(next) -> {
        let #(changes, effects) = moved(state, next)
        Reaction(changes, effects)
      }
    }
  }
}

/// The change and the effects of a decision that gave `next`: the state
/// it moves to, if it is another, and the decision's own effects, then
/// where the run stands, which its turn makes into its timers' changes.
fn moved(
  state: state,
  next: Next(state, timer),
) -> #(List(state), List(Effect(timer))) {
  let #(to, effects, standing) = case next {
    Wait(state:, until:, effects:) -> #(
      state,
      effects,
      effect.WaitsOn(
        dict.to_list(until.by_timer)
        |> list.sort(fn(a, b) { timestamp.compare(a.1, b.1) }),
      ),
    )
    Rest(state:, effects:) -> #(state, effects, effect.Rests)
    Keep(state:, effects:) -> #(state, effects, effect.Keeps)
  }
  let changes = case to == state {
    True -> []
    False -> [to]
  }
  // An author's effect is always kept: one that arms or disarms cannot be
  // written at the timer type `NoTimer`, which has no value.
  let own =
    list.filter_map(effects, fn(one) {
      shire.effect_data(one) |> effect.retimed |> result.map(shire.effect_of)
    })
  #(changes, list.append(own, [shire.effect_of(effect.Stand(standing))]))
}
