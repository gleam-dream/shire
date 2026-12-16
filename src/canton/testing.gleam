//// Checks for what an author writes against the library: today, a
//// storage against its decider.

import canton.{type Decider, type Decision, Accept, Owe, Refuse}
import canton/backend.{type Backend, type TurnFailure, Commit, Record, Rollback}
import canton/contract.{type Name, type Partition}
import canton/storage.{type LoadError, type SaveError, type Storage}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string

/// Where a storage first disagreed with its decider. Commands are counted
/// from 1, in the order given; `after: 0` is before any command.
pub type Mismatch(state, command, signal, change, refusal) {
  /// After the first `after` commands, `load` of the whole partition gave
  /// `loaded`, where the fold of `evolve` over the accepted changes gives
  /// `expected`.
  StateDiffers(after: Int, loaded: state, expected: state)
  /// The `at`th command decided `loaded` on what `load` gave for it, and
  /// `expected` on the fold, at the same time: the load left out something
  /// the command needs.
  DecidesOtherwise(
    at: Int,
    command: command,
    loaded: Decision(signal, change, refusal),
    expected: Decision(signal, change, refusal),
  )
  /// The `at`th command's load (`0`: a load of the whole partition before
  /// any command) failed.
  LoadBroke(at: Int, error: LoadError)
  /// The `at`th command's save failed.
  SaveBroke(at: Int, error: SaveError)
  /// The `at`th command's turn failed in the backend.
  TurnBroke(at: Int, failure: TurnFailure)
}

/// Whether `storage` keeps what `decider` decides: on `backend`, in
/// `partition` of `context`, which must hold nothing yet, each command of
/// `commands` runs in a turn of its own, as the library runs it: `load`
/// for the command, `decide` at the backend's time, and `save` of the
/// accepted changes, which commit. Before the first command and after each, `load` of the whole
/// partition (as `system.read` loads it) must equal the fold of `evolve`
/// from `initial` over the changes accepted so far; and each command must
/// decide on what `load` gave for it as it decides on that fold, so a
/// storage may load only what a command needs. The first disagreement is
/// the answer.
pub fn storage_conforms(
  storage storage: Storage(state, command, change),
  decider decider: Decider(state, command, signal, change, refusal),
  initial initial: state,
  commands commands: List(command),
  on backend: Backend,
  context context: Name,
  partition partition: Partition,
) -> Result(Nil, Mismatch(state, command, signal, change, refusal)) {
  let whole = fn(after, expected) {
    let loaded =
      backend.query(context, partition, fn(native) {
        let turn = storage.open(context:, partition:, native:, writable: False)
        to_dynamic(storage.load(turn, storage.Whole))
      })
      |> result.map(fn(read) { from_dynamic(read.0) })
      |> result.map_error(fn(failure) {
        storage.LoadFailed(string.inspect(failure))
      })
      |> result.flatten
    case loaded {
      Error(error) -> Error(LoadBroke(at: after, error:))
      Ok(loaded) if loaded == expected -> Ok(Nil)
      Ok(loaded) -> Error(StateDiffers(after:, loaded:, expected:))
    }
  }
  use Nil <- result.try(whole(0, initial))
  list.index_map(commands, fn(command, i) { #(i + 1, command) })
  |> list.try_fold(initial, fn(expected, step) {
    let #(at, command) = step
    use after <- result.try(one(
      storage,
      decider,
      backend,
      context,
      partition,
      at,
      command,
      expected,
    ))
    use Nil <- result.try(whole(at, after))
    Ok(after)
  })
  |> result.replace(Nil)
}

/// The `at`th command, in a turn of its own: the state after it.
fn one(
  storage: Storage(state, command, change),
  decider: Decider(state, command, signal, change, refusal),
  backend: Backend,
  context: Name,
  partition: Partition,
  at: Int,
  command: command,
  expected: state,
) -> Result(state, Mismatch(state, command, signal, change, refusal)) {
  let now = backend.now()
  let entry =
    backend.Entry(
      id: contract.id("canton/testing " <> int.to_string(at)),
      guard: backend.Unguarded,
    )
  let ran =
    backend.turn(context, partition, entry, fn(session) {
      let turn =
        storage.open(
          context:,
          partition:,
          native: session.native,
          writable: True,
        )
      let #(ending, outcome) = case storage.load(turn, storage.For(command)) {
        Error(error) -> #(Rollback, Error(LoadBroke(at:, error:)))
        Ok(loaded) -> {
          let decided = decider.decide(loaded, now, command)
          let wanted = decider.decide(expected, now, command)
          case decided == wanted, decided {
            False, _ -> #(
              Rollback,
              Error(DecidesOtherwise(
                at:,
                command:,
                loaded: decided,
                expected: wanted,
              )),
            )
            True, Accept(changes, _) | True, Owe(changes, _) ->
              case
                storage.save(
                  turn,
                  storage.Changed(
                    before: loaded,
                    changes:,
                    after: list.fold(changes, loaded, decider.evolve),
                  ),
                )
              {
                Error(error) -> #(Rollback, Error(SaveBroke(at:, error:)))
                Ok(Nil) -> #(
                  Commit(
                    record: Record(
                      id: contract.id("canton/testing " <> int.to_string(at)),
                      command: "",
                      outcome: backend.WasApplied(""),
                      source: backend.Direct(""),
                      at: now,
                    ),
                    lines: [],
                    timers: [],
                    owes: None,
                    settled: [],
                  ),
                  Ok(list.fold(changes, expected, decider.evolve)),
                )
              }
            True, Refuse(_) -> #(Rollback, Ok(expected))
          }
        }
      }
      #(ending, to_dynamic(outcome))
    })
  case ran {
    Error(failure) -> Error(TurnBroke(at:, failure:))
    Ok(outcome) -> from_dynamic(outcome)
  }
}

@external(erlang, "canton_ffi", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "canton_ffi", "identity")
fn from_dynamic(value: Dynamic) -> a
