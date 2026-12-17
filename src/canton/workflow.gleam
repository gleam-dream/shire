//// A workflow: a context whose runs wait on deadlines or rest, defined on
//// the same builder as any context (`canton.context`), through the
//// functions here. An author writes `decide`, from a state, the time and
//// a command to what comes `Next` and when the command is answered
//// (`Answering`), or a refusal; and a reaction, from a
//// state, the time and what was heard, or the timer of a deadline that
//// fired, to what comes next, or the reason the run cannot take it, which
//// sets it aside for a person (`canton.SetAside`). `deciding` lifts the
//// first for `canton.accepts`, `reacting` the second for `canton.hears`
//// and `canton.timers`; `evolve` is the context's `evolve`. A run's
//// storage keeps its state, and nothing else:
////
//// ```gleam
//// canton.context(
////   named:,
////   storage: storage.document(codec: states(), initial: fn(_) { New }),
////   evolve: workflow.evolve,
//// )
//// |> canton.accepts(inbox(), decide: workflow.deciding(decide))
//// |> canton.hears([...], react: workflow.reacting(react))
//// |> canton.timers(codec: timers(), fire: workflow.reacting(fire))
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
//// A run's deadlines are its partition's timers (`canton.arm`), and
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
//// - A move's own effects never arm or disarm: where the run stands
////   decides every one of its timers, so its timers end as the move says.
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
//// the run then rests, and is owed (`canton.Owe`) until the run next rests
//// if it waits. Either way the answer is the context's `answer` of the
//// state after the move, and the move and its effects are the same.
//// Every move that leaves the run with nothing armed, by `decide` or by a
//// reaction, a deadline's firing among them, settles every answer the
//// partition owes (`canton.settle_all`), after the move's own effects and
//// the deadlines'; an answer given in its turn is never owed, so no rest
//// settles it again. A refused command is answered in its turn; a tell
//// owes nobody.
////
//// ## Runs stored before
////
//// A run was once stored with its deadlines beside its state. `reading`
//// reads that text as its state, so a run stored so carries on: its
//// deadlines are its timers, which were armed as it said.

import canton.{
  type Decision, type Effect, type Reaction, Accept, Owe, Reaction, Refuse,
  SetAside,
}
import canton/contract.{type Codec, Codec}
import canton/internal/effect
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleam/time/timestamp.{type Timestamp}

/// What a decision moves a run to, with its own effects.
pub type Next(state, timer) {
  /// Wait in `state` for the deadlines `until`: each fires its timer at
  /// its instant, unless a later move drops it or names another instant.
  Wait(state: state, until: Deadlines(timer), effects: List(Effect(timer)))
  /// Rest in `state`: want nothing, with nothing armed.
  Rest(state: state, effects: List(Effect(timer)))
  /// Keep in `state` the run's timers as they stand: waiting on the same
  /// deadlines, or resting. In the state it was in, nothing changes.
  Keep(state: state, effects: List(Effect(timer)))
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
/// changes, the command it accepts (`canton.NoCommand` for one that only
/// listens), the timers its deadlines fire (`canton.NoTimer` for one that
/// never waits), what it answers and what it refuses.
pub type Defined(state, command, timer, answer, refusal) =
  canton.Defined(state, state, command, timer, answer, refusal)

/// A workflow's `evolve`: its one change is the state a move leaves the
/// run in.
pub fn evolve(_state: state, moved: state) -> state {
  moved
}

/// A workflow's `decide`, for `canton.accepts`: from a state, the time and
/// a command to what comes `Next` and when the command is answered, or a
/// refusal. A command answered now is accepted (`canton.Accept`); one
/// answered at rest is owed (`canton.Owe`), and answered in its own turn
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

/// A workflow's reaction, for `canton.hears` and `canton.timers` alike:
/// from a state, the time and what was heard, or the timer of a deadline
/// that fired, to what comes `Next`, or the reason the run cannot take it,
/// which sets it aside for a person (`canton.SetAside`).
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
/// it moves to, if it is another, and the decision's own effects, but for
/// any arming or disarming, then where the run stands, which its turn
/// makes into its timers' changes.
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
  let own =
    list.filter(effects, fn(one) {
      case canton.effect_data(one) {
        effect.Arm(..) | effect.Disarm(..) | effect.Stand(..) -> False
        _ -> True
      }
    })
  #(changes, list.append(own, [canton.effect_of(effect.Stand(standing))]))
}

/// The codec of a workflow's state, given the codec `state` it writes
/// with: it reads that, and a run as an earlier version of the library
/// stored it, its state beside its deadlines, as its state alone.
pub fn reading(state state: Codec(state)) -> Codec(state) {
  Codec(encode: state.encode, decode: fn(text) {
    case stored_run(text) {
      Ok(written) -> state.decode(written)
      Error(Nil) -> state.decode(text)
    }
  })
}

/// The text of the state of a run as an earlier version of the library
/// stored it, if `text` is one, read to its end: `resting|` and the
/// state's field, or `waiting|`, the count of deadlines, the state's field
/// and each deadline: its seconds, its nanoseconds and its timer's field.
fn stored_run(text: String) -> Result(String, Nil) {
  case text {
    "resting|" <> rest -> {
      use #(state, rest) <- result.try(read_field(rest))
      use <- bool.guard(rest != "", Error(Nil))
      Ok(state)
    }
    "waiting|" <> rest -> {
      use #(count, rest) <- result.try(read_int(rest))
      use <- bool.guard(count < 1, Error(Nil))
      use #(state, rest) <- result.try(read_field(rest))
      use rest <- result.try(
        list.repeat(Nil, count)
        |> list.try_fold(rest, fn(rest, _) {
          use #(_, rest) <- result.try(read_int(rest))
          use #(_, rest) <- result.try(read_int(rest))
          use #(_, rest) <- result.map(read_field(rest))
          rest
        }),
      )
      use <- bool.guard(rest != "", Error(Nil))
      Ok(state)
    }
    _ -> Error(Nil)
  }
}

/// A field written with its length in bytes before it, and the text after
/// it.
fn read_field(text: String) -> Result(#(String, String), Nil) {
  use #(size, rest) <- result.try(string.split_once(text, ":"))
  use size <- result.try(int.parse(size))
  let bytes = bit_array.from_string(rest)
  let total = bit_array.byte_size(bytes)
  use <- bool.guard(size < 0 || size > total, Error(Nil))
  use one <- result.try(
    bit_array.slice(bytes, 0, size) |> result.try(bit_array.to_string),
  )
  use after <- result.map(
    bit_array.slice(bytes, size, total - size)
    |> result.try(bit_array.to_string),
  )
  #(one, after)
}

/// An integer and the `|` after it, and the text after that.
fn read_int(text: String) -> Result(#(Int, String), Nil) {
  use #(number, rest) <- result.try(string.split_once(text, "|"))
  use number <- result.map(int.parse(number))
  #(number, rest)
}
