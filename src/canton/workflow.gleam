//// A workflow: a decider whose runs wait on deadlines or rest. An author
//// writes `decide`, from a state, the time and a command to what comes
//// `Next`, or a refusal; and `react`, from a state, the time and a signal
//// to what comes next, or the reason the run cannot take it, which sets
//// the signal aside for a person (`canton.SetAside`). Both see every input in every
//// state: a run that rests still hears a late answer, and may correct its
//// record or wait again. `decider` compiles the workflow into an ordinary
//// `Decider` over a `Run`, run as any context's: there is no second
//// runtime.
////
//// ## Waiting and resting
////
//// A run **waits** on a non-empty set of deadlines (`Wait`), each an
//// instant and the signal it fires, or **rests** (`Rest`): it wants
//// nothing, and nothing of it is armed. A wait cannot be built without a
//// deadline. One signal is one deadline: naming a signal again in a set
//// replaces its instant. A `Stay` leaves the run as it stands, its
//// deadlines with it.
////
//// ## The deadlines
////
//// Each deadline is a timer of the library's (`canton.arm`), identified by
//// its signal. The compiled decider keeps the timers as the run says by
//// difference:
////
//// - After a move's own effects, in their order, it disarms each signal
////   the run no longer waits on, then arms each deadline that is new or
////   whose instant changed. A deadline declared again unchanged moves
////   nothing, so a change of state never moves a deadline.
//// - A deadline whose signal the move's own effects arm or disarm is
////   armed again after them, at its instant: the run's timers end as the
////   run says.
//// - A deadline that fired is spent. Declared again unchanged it is not
////   armed again, so it never fires in a loop; a run that waits with every
////   deadline spent has nothing armed, which `awake` reports to the
////   reconciliation. To wait again on the same signal, name a new instant.
//// - An earlier instance of a deadline never reaches `react`: a deadline
////   moved or dropped is armed anew or disarmed in the move's own commit,
////   and a timer fires only if its instance is still the armed one.
////
//// A late command is refused by its time, not by a timer: `decide` is
//// given the turn's instant, and compares it with the run's deadlines.
////
//// ## Answers
////
//// A workflow answers when its run rests. A command after which the run
//// rests is answered in its turn; one after which it waits is owed
//// (`canton.Owe`) until the run next rests. Every move that takes a
//// waiting run to a rest, by `decide` or by `react`, settles every answer
//// the partition owes (`canton.settle_all`), after the move's own effects
//// and the deadlines'. A refused command is answered in its turn; a tell
//// owes nobody.
////
//// ## The initial run
////
//// The storage owns the run of a partition that holds nothing, and is
//// given `initial_run(workflow)` for it, the workflow's initial state,
//// resting, as in `memory.storage(workflow.initial_run(flow))`.

import canton.{
  type Decider, type Effect, Accept, Decider, Owe, Reaction, Refuse, SetAside,
}
import canton/contract.{type Codec, type DecodeError, Codec, DecodeError}
import canton/internal/effect
import canton/system.{type Context, type Invariant}
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/timestamp.{type Timestamp}

/// A workflow's rules: its `initial` state; what a command does to a run's
/// state at the time of its turn (`decide`), which may refuse it; and what
/// a signal does to it (`react`), which may set it aside for a person,
/// with the reason, when the run cannot take it.
pub type Workflow(state, command, signal, refusal) {
  Workflow(
    initial: state,
    decide: fn(state, Timestamp, command) ->
      Result(Next(state, signal), refusal),
    react: fn(state, Timestamp, signal) -> Result(Next(state, signal), String),
  )
}

/// What a decision moves a run to, with its own effects.
pub type Next(state, signal) {
  /// Wait in `state` for the deadlines `until`: each fires its signal at
  /// its instant, unless a later move drops it or names another instant.
  Wait(state: state, until: Deadlines(signal), effects: List(Effect(signal)))
  /// Rest in `state`: want nothing, with nothing armed.
  Rest(state: state, effects: List(Effect(signal)))
  /// Nothing changes: the run stands as it is, its deadlines with it.
  Stay(effects: List(Effect(signal)))
}

/// One deadline: the instant `at`, by the backend's clock, and the signal
/// it fires then.
pub type Deadline(signal) {
  Deadline(at: Timestamp, fires: signal)
}

/// A set of deadlines that is never empty, one per signal: what a wait
/// waits on. Two sets with the same deadlines are equal, whatever order
/// they were named in.
pub opaque type Deadlines(signal) {
  Deadlines(by_signal: Dict(signal, Timestamp))
}

/// The set of one deadline: `fires` at `at`.
pub fn deadline(at at: Timestamp, fires fires: signal) -> Deadlines(signal) {
  Deadlines(dict.from_list([#(fires, at)]))
}

/// The set with one deadline more: `fires` at `at`. A signal the set names
/// already is now due at `at`.
pub fn also(
  deadlines: Deadlines(signal),
  at at: Timestamp,
  fires fires: signal,
) -> Deadlines(signal) {
  Deadlines(dict.insert(deadlines.by_signal, fires, at))
}

/// The deadlines of a set, the earliest first.
pub fn deadlines(of deadlines: Deadlines(signal)) -> List(Deadline(signal)) {
  dict.to_list(deadlines.by_signal)
  |> list.map(fn(one) { Deadline(at: one.1, fires: one.0) })
  |> list.sort(fn(a, b) { timestamp.compare(a.at, b.at) })
}

/// A run of a workflow, as its storage keeps it: its state, and where it
/// stands. Plain data: a screen shows it, a migration changes it.
pub type Run(state, signal) {
  Run(state: state, standing: Standing(signal))
}

/// Where a run stands.
pub type Standing(signal) {
  /// It waits on these deadlines.
  Waiting(until: Deadlines(signal))
  /// It wants nothing, and nothing of it is armed.
  Resting
}

/// The one change of a workflow's decider: the run moved, to a wait or to
/// a rest.
pub type Moved(state, signal) {
  /// It moved to wait in `state` on the deadlines `until`.
  MovedToWait(state: state, until: Deadlines(signal))
  /// It moved to rest in `state`.
  MovedToRest(state: state)
}

/// The run of a partition that holds nothing: the workflow's initial
/// state, resting. What its storage loads for such a partition.
pub fn initial_run(
  workflow: Workflow(state, command, signal, refusal),
) -> Run(state, signal) {
  Run(workflow.initial, Resting)
}

/// The workflow as a decider over its runs. See the module's documentation
/// for how it keeps the deadlines.
pub fn decider(
  workflow: Workflow(state, command, signal, refusal),
) -> Decider(Run(state, signal), command, signal, Moved(state, signal), refusal) {
  Decider(
    decide: fn(run: Run(state, signal), at, command) {
      case workflow.decide(run.state, at, command) {
        Error(refusal) -> Refuse(refusal)
        Ok(next) -> {
          let #(changes, effects, to) = moved(run, next)
          case to {
            Waiting(_) -> Owe(changes, effects)
            Resting -> Accept(changes, effects)
          }
        }
      }
    },
    react: fn(run: Run(state, signal), at, signal) {
      case workflow.react(run.state, at, signal) {
        Error(because) -> SetAside(because)
        Ok(next) -> {
          let #(changes, effects, _) = moved(run, next)
          Reaction(changes, effects)
        }
      }
    },
    evolve:,
  )
}

/// A run after one change: where the change says it moved.
pub fn evolve(
  _run: Run(state, signal),
  moved: Moved(state, signal),
) -> Run(state, signal) {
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
  run: Run(state, signal),
  next: Next(state, signal),
) -> #(List(Moved(state, signal)), List(Effect(signal)), Standing(signal)) {
  let #(change, effects) = case next {
    Wait(state:, until:, effects:) -> #(
      Some(MovedToWait(state:, until:)),
      effects,
    )
    Rest(state:, effects:) -> #(Some(MovedToRest(state:)), effects)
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
/// move's own `effects`: the disarm of each signal left, then the arming of
/// each deadline new, moved, or touched by the move's own effects.
fn kept(
  from: Standing(signal),
  to: Standing(signal),
  effects: List(Effect(signal)),
) -> List(Effect(signal)) {
  let before = by_signal(from)
  let after = by_signal(to)
  let left =
    dict.keys(before)
    |> list.filter(fn(signal) { !dict.has_key(after, signal) })
    |> list.map(canton.disarm)
  let entered =
    deadlines_of(to)
    |> list.filter(fn(one) {
      dict.get(before, one.fires) != Ok(one.at)
      || list.any(effects, touches(_, one.fires))
    })
    |> list.map(fn(one) { canton.arm(at: one.at, signal: one.fires) })
  list.append(left, entered)
}

fn by_signal(standing: Standing(signal)) -> Dict(signal, Timestamp) {
  case standing {
    Waiting(until:) -> until.by_signal
    Resting -> dict.new()
  }
}

fn deadlines_of(standing: Standing(signal)) -> List(Deadline(signal)) {
  case standing {
    Waiting(until:) -> deadlines(until)
    Resting -> []
  }
}

/// Whether an effect arms or disarms the timer of `signal`.
fn touches(one: Effect(signal), signal: signal) -> Bool {
  case canton.effect_data(one) {
    effect.Arm(signal: armed, ..) -> armed == signal
    effect.Disarm(signal: disarmed) -> disarmed == signal
    _ -> False
  }
}

/// The reconciliation's check that every run that waits has a deadline
/// armed: a run whose every deadline fired and that waits on them still
/// has nothing to wake it, and is named, with its deadlines.
pub fn awake(
  of ctx: Context(Run(state, signal), command, signal, answer, refusal, origin),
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
                list.any(armed, fn(timer) { timer.signal == deadline.fires })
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

/// The codec of a run, given the codecs of its state and of its signals:
/// what a storage that writes text keeps a workflow's runs with. Each
/// field is written with its length, so any text the two codecs write is
/// read back as it was.
pub fn run_codec(
  state state: Codec(state),
  signal signal: Codec(signal),
) -> Codec(Run(state, signal)) {
  Codec(
    encode: fn(run: Run(state, signal)) {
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
              <> field(signal.encode(one.fires))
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
                signal,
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
