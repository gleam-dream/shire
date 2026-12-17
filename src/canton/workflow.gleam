//// A workflow: a context whose runs wait on deadlines or rest, defined on
//// the same builder as any context (`canton.context`), through the
//// functions here. An author writes `decide`, from a state, the time and
//// a command to what comes `Next` and when the command is answered
//// (`Answering`), or a refusal; and a reaction, from a
//// state, the time and what was heard, or the timer of a deadline that
//// fired, to what comes next, or the reason the run cannot take it, which
//// sets it aside for a person (`canton.SetAside`). `deciding` lifts the
//// first for `canton.accepts`, `reacting` the second for `canton.hears`
//// and `canton.timers`; `evolve` is the context's `evolve`, and its
//// storage starts each partition `resting`:
////
//// ```gleam
//// canton.context(
////   named:,
////   storage: storage.document(codec: workflow.run_codec(states(), timers()),
////     initial: workflow.resting(fn(_partition) { New })),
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
//// replaces its instant. A `Keep` keeps the run's standing as it stood,
//// in the state it names: a run that waits waits on the same deadlines,
//// as if they were declared again unchanged, and a run that rests rests.
//// Every move names the state it leaves the run in; a `Keep` in the
//// state the run was in changes nothing.
////
//// ## The deadlines
////
//// Each deadline is a timer of the library's (`canton.arm`). The lifted
//// functions keep the timers as the run says by difference:
////
//// - After a move's own effects, in their order, they disarm each timer
////   the run no longer waits on, then arm each deadline that is new or
////   whose instant changed. A deadline declared again unchanged moves
////   nothing, so a change of state never moves a deadline.
//// - A deadline whose timer the move's own effects arm or disarm is
////   armed again after them, at its instant: the run's timers end as the
////   run says.
//// - A deadline that fired is spent. Declared again unchanged it is not
////   armed again, so it never fires in a loop; a run that waits with every
////   deadline spent has nothing armed, which `awake` reports to the
////   reconciliation. To wait again on the same timer, name a new instant.
//// - An earlier instance of a deadline never fires: a deadline moved or
////   dropped is armed anew or disarmed in the move's own commit, and a
////   timer fires only if its instance is still the armed one.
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
//// Every move that takes a waiting run to a rest, by `decide` or by a
//// reaction, settles every answer the partition owes
//// (`canton.settle_all`), after the move's own effects and the
//// deadlines'; an answer given in its turn is never owed, so no rest
//// settles it again. A refused command is answered in its turn; a tell
//// owes nobody.

import canton.{
  type Decision, type Effect, type Reaction, Accept, Owe, Reaction, Refuse,
  SetAside,
}
import canton/contract.{
  type Codec, type DecodeError, type Partition, Codec, DecodeError,
}
import canton/internal/effect
import canton/system.{type Context, type Invariant}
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
  /// Keep in `state` the standing the run has: waiting on the same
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

/// The set of one deadline: `fires` at `at`.
pub fn deadline(at at: Timestamp, fires fires: timer) -> Deadlines(timer) {
  Deadlines(dict.from_list([#(fires, at)]))
}

/// The set with one deadline more: `fires` at `at`. A timer the set names
/// already is now due at `at`.
pub fn also(
  deadlines: Deadlines(timer),
  at at: Timestamp,
  fires fires: timer,
) -> Deadlines(timer) {
  Deadlines(dict.insert(deadlines.by_timer, fires, at))
}

/// The deadlines of a set, the earliest first.
pub fn deadlines(of deadlines: Deadlines(timer)) -> List(Deadline(timer)) {
  dict.to_list(deadlines.by_timer)
  |> list.map(fn(one) { Deadline(at: one.1, fires: one.0) })
  |> list.sort(fn(a, b) { timestamp.compare(a.at, b.at) })
}

/// A run of a workflow, as its storage keeps it: its state, and where it
/// stands. Plain data: a screen shows it, a migration changes it.
pub type Run(state, timer) {
  Run(state: state, standing: Standing(timer))
}

/// Where a run stands.
pub type Standing(timer) {
  /// It waits on these deadlines.
  Waiting(until: Deadlines(timer))
  /// It wants nothing, and nothing of it is armed.
  Resting
}

/// The one change of a workflow: the run moved, to a wait or to a rest.
pub type Moved(state, timer) {
  /// It moved to wait in `state` on the deadlines `until`.
  MovedToWait(state: state, until: Deadlines(timer))
  /// It moved to rest in `state`.
  MovedToRest(state: state)
}

/// A workflow as a complete definition: its runs, its moves, the command
/// it accepts (`canton.NoCommand` for one that only listens), the timers
/// its deadlines fire (`canton.NoTimer` for one that never waits), what
/// it answers and what it refuses.
pub type Defined(state, command, timer, answer, refusal) =
  canton.Defined(
    Run(state, timer),
    Moved(state, timer),
    command,
    timer,
    answer,
    refusal,
  )

/// The run of a partition that holds nothing: the state `initial` names
/// for the partition, resting. What a workflow's storage is given.
pub fn resting(
  initial: fn(Partition) -> state,
) -> fn(Partition) -> Run(state, timer) {
  fn(partition) { Run(initial(partition), Resting) }
}

/// A workflow's `decide`, for `canton.accepts`: from a state, the time and
/// a command to what comes `Next` and when the command is answered, or a
/// refusal. A command answered now, or answered at rest after which the
/// run rests, is answered in its turn (`canton.Accept`); one answered at
/// rest after which the run waits is owed until the run next rests
/// (`canton.Owe`).
pub fn deciding(
  decide: fn(state, Timestamp, command) ->
    Result(Answering(state, timer), refusal),
) -> fn(Run(state, timer), Timestamp, command) ->
  Decision(Moved(state, timer), timer, refusal) {
  fn(run: Run(state, timer), at, command) {
    case decide(run.state, at, command) {
      Error(refusal) -> Refuse(refusal)
      Ok(answering) -> {
        let #(changes, effects, to) = moved(run, answering.next)
        case answering, to {
          AnswerAtRest(_), Waiting(_) -> Owe(changes, effects)
          AnswerAtRest(_), Resting | AnswerNow(_), _ -> Accept(changes, effects)
        }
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
) -> fn(Run(state, timer), Timestamp, input) ->
  Reaction(Moved(state, timer), timer) {
  fn(run: Run(state, timer), at, input) {
    case react(run.state, at, input) {
      Error(because) -> SetAside(because)
      Ok(next) -> {
        let #(changes, effects, _) = moved(run, next)
        Reaction(changes, effects)
      }
    }
  }
}

/// A run after one change: where the change says it moved. A workflow's
/// `evolve`.
pub fn evolve(
  _run: Run(state, timer),
  moved: Moved(state, timer),
) -> Run(state, timer) {
  case moved {
    MovedToWait(state:, until:) -> Run(state, Waiting(until))
    MovedToRest(state:) -> Run(state, Resting)
  }
}

/// The change and the effects of a decision that gave `next`, and where
/// the run then stands: its move, if it is one, with the decision's own
/// effects and, after them, the deadlines' and, if the move took a waiting
/// run to a rest, the settling of every answer the partition owes.
fn moved(
  run: Run(state, timer),
  next: Next(state, timer),
) -> #(List(Moved(state, timer)), List(Effect(timer)), Standing(timer)) {
  let #(change, effects) = case next {
    Wait(state:, until:, effects:) -> #(MovedToWait(state:, until:), effects)
    Rest(state:, effects:) -> #(MovedToRest(state:), effects)
    Keep(state:, effects:) ->
      case run.standing {
        Waiting(until:) -> #(MovedToWait(state:, until:), effects)
        Resting -> #(MovedToRest(state:), effects)
      }
  }
  let to = evolve(run, change)
  let changes = case to == run {
    False -> [change]
    True -> []
  }
  let settles = case run.standing, to.standing {
    Waiting(_), Resting -> [canton.settle_all()]
    _, _ -> []
  }
  #(
    changes,
    list.flatten([effects, kept(run.standing, to.standing, effects), settles]),
    to.standing,
  )
}

/// The timers' effects of a move from one standing to another, after the
/// move's own `effects`: the disarm of each timer left, then the arming of
/// each deadline new, moved, or touched by the move's own effects.
fn kept(
  from: Standing(timer),
  to: Standing(timer),
  effects: List(Effect(timer)),
) -> List(Effect(timer)) {
  let before = by_timer(from)
  let after = by_timer(to)
  let left =
    dict.keys(before)
    |> list.filter(fn(timer) { !dict.has_key(after, timer) })
    |> list.map(canton.disarm)
  let entered =
    deadlines_of(to)
    |> list.filter(fn(one) {
      dict.get(before, one.fires) != Ok(one.at)
      || list.any(effects, touches(_, one.fires))
    })
    |> list.map(fn(one) { canton.arm(at: one.at, timer: one.fires) })
  list.append(left, entered)
}

fn by_timer(standing: Standing(timer)) -> Dict(timer, Timestamp) {
  case standing {
    Waiting(until:) -> until.by_timer
    Resting -> dict.new()
  }
}

fn deadlines_of(standing: Standing(timer)) -> List(Deadline(timer)) {
  case standing {
    Waiting(until:) -> deadlines(until)
    Resting -> []
  }
}

/// Whether an effect arms or disarms the timer of `timer`.
fn touches(one: Effect(timer), timer: timer) -> Bool {
  case canton.effect_data(one) {
    effect.Arm(timer: armed, ..) -> armed == timer
    effect.Disarm(timer: disarmed) -> disarmed == timer
    _ -> False
  }
}

/// The reconciliation's check that every run that waits has a deadline
/// armed: a run whose every deadline fired and that waits on them still
/// has nothing to wake it, and is named, with its deadlines.
pub fn awake(
  of ctx: Context(Run(state, timer), command, timer, answer, refusal, origin),
) -> Invariant {
  system.invariant(
    named: "a run that waits has a deadline armed",
    over: system.view(of: ctx, by: fn(ctx, partition) {
      use read <- result.map(system.read(ctx, partition))
      #(read.state, read.armed)
    }),
    check: fn(runs) {
      list.filter_map(runs, fn(one) {
        let #(partition, #(run, armed)) = one
        case run.standing {
          Waiting(until:) ->
            case
              list.any(deadlines(until), fn(deadline) {
                list.any(armed, fn(timer) { timer.timer == deadline.fires })
              })
            {
              True -> Error(Nil)
              False ->
                Ok(
                  contract.partition_text(partition)
                  <> " waits on "
                  <> string.inspect(deadlines(until))
                  <> " with nothing armed",
                )
            }
          Resting -> Error(Nil)
        }
      })
    },
  )
}

/// The codec of a run, given the codecs of its state and of its timers:
/// what a storage that writes text keeps a workflow's runs with. Each
/// field is written with its length, so any text the two codecs write is
/// read back as it was.
pub fn run_codec(
  state state: Codec(state),
  timer timer: Codec(timer),
) -> Codec(Run(state, timer)) {
  Codec(
    encode: fn(run: Run(state, timer)) {
      let state = field(state.encode(run.state))
      case run.standing {
        Resting -> "resting|" <> state
        Waiting(until:) -> {
          let deadlines = deadlines(until)
          "waiting|"
          <> int.to_string(list.length(deadlines))
          <> "|"
          <> state
          <> string.concat(
            list.map(deadlines, fn(one) {
              let #(seconds, nanoseconds) =
                timestamp.to_unix_seconds_and_nanoseconds(one.at)
              int.to_string(seconds)
              <> "|"
              <> int.to_string(nanoseconds)
              <> "|"
              <> field(timer.encode(one.fires))
            }),
          )
        }
      }
    },
    decode: fn(text) {
      let unreadable = DecodeError("not a run: " <> text)
      case text {
        "resting|" <> rest -> {
          use #(state, _) <- result.try(read_field(rest, state, unreadable))
          Ok(Run(state, Resting))
        }
        "waiting|" <> rest -> {
          use #(count, rest) <- result.try(read_int(rest, unreadable))
          use #(state, rest) <- result.try(read_field(rest, state, unreadable))
          use #(read, _) <- result.try(
            list.repeat(Nil, count)
            |> list.try_fold(#([], rest), fn(read, _) {
              let #(read, rest) = read
              use #(seconds, rest) <- result.try(read_int(rest, unreadable))
              use #(nanoseconds, rest) <- result.try(read_int(rest, unreadable))
              use #(fires, rest) <- result.try(read_field(
                rest,
                timer,
                unreadable,
              ))
              let at =
                timestamp.from_unix_seconds_and_nanoseconds(
                  seconds,
                  nanoseconds,
                )
              Ok(#([#(fires, at), ..read], rest))
            }),
          )
          case read {
            [] -> Error(unreadable)
            _ -> Ok(Run(state, Waiting(Deadlines(dict.from_list(read)))))
          }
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
