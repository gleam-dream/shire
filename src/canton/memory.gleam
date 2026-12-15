//// The memory backend: everything a turn writes kept as values by one
//// process, with the same promises as any backend (see `canton/backend`).
//// For tests and the simulation. Time comes from a manual `Clock`; nothing
//// here reads the wall clock, sleeps, or starts a timer.

import canton.{type Decider}
import canton/backend.{
  type Backend, type Ending, type Failure, type Line, type Record, type Session,
  type Timer, type TimerChange, Armed, Backend, Commit, Disarmed, Rollback,
  Session, StoreDown, Timer, TurnCrashed,
}
import canton/contract.{type Id, type Name, type Partition}
import canton/storage.{type Storage, LoadFailed, SaveFailed, Storage}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}

// The clock.

/// A clock that moves only when a test moves it. It holds its time in an
/// atomic cell, not a process.
pub opaque type Clock {
  Clock(cell: Cell)
}

type Cell

/// A clock that reads `at` until it is set or advanced.
pub fn clock(at at: Timestamp) -> Clock {
  Clock(new_cell(nanoseconds(at)))
}

/// The clock's time.
pub fn now(clock: Clock) -> Timestamp {
  let ns = cell_get(clock.cell)
  timestamp.from_unix_seconds_and_nanoseconds(0, ns)
}

/// Set the clock to `to`.
pub fn set(clock: Clock, to to: Timestamp) -> Nil {
  cell_set(clock.cell, nanoseconds(to))
}

/// Move the clock forward by `by`.
pub fn advance(clock: Clock, by by: Duration) -> Nil {
  set(clock, timestamp.add(now(clock), by))
}

fn nanoseconds(at: Timestamp) -> Int {
  let #(seconds, ns) = timestamp.to_unix_seconds_and_nanoseconds(at)
  seconds * 1_000_000_000 + ns
}

// The backend.

/// A memory backend on `clock`. It starts the one process that keeps its
/// data, linked to the caller.
pub fn backend(clock: Clock) -> Backend {
  let keeper = start_keeper()
  Backend(
    native: to_dynamic(MemoryBackend(keeper)),
    now: fn() { now(clock) },
    turn: fn(context, partition, work) {
      turn(keeper, context, partition, work)
    },
    query: fn(context, partition) {
      to_dynamic(MemoryTurn(keeper, context, partition, None))
    },
  )
}

/// What one partition of one context holds outside its storage: what is
/// needed to check what its turns wrote.
pub type Snapshot {
  Snapshot(
    /// Each command id recorded, in the order of their ids.
    recorded: List(Record),
    /// The outbox lines, in the order they were written.
    lines: List(Line),
    /// The timer rows, in the order of their keys.
    timers: List(Timer),
  )
}

/// The backend is not a memory backend.
pub type NotMemory {
  NotMemory
}

/// What `partition` of `context` holds in a memory backend.
pub fn snapshot(
  of backend: Backend,
  context context: Name,
  partition partition: Partition,
) -> Result(Snapshot, NotMemory) {
  use MemoryBackend(keeper) <- result.map(
    memory_backend(backend.native) |> result.replace_error(NotMemory),
  )
  let kept =
    process.call_forever(keeper, Get(#(context, partition), _))
    |> option.unwrap(empty())
  Snapshot(
    recorded: dict.values(kept.recorded)
      |> list.sort(fn(a, b) {
        string.compare(contract.id_text(a.id), contract.id_text(b.id))
      }),
    lines: list.reverse(kept.lines),
    timers: dict.values(kept.timers)
      |> list.sort(fn(a, b) { string.compare(a.key, b.key) }),
  )
}

/// A storage for any decider, holding each partition's state as a value in
/// the memory backend: `save` folds the decider's `evolve` over the state
/// as loaded. Only a memory backend's turns can load or save it.
pub fn storage(
  initial: state,
  decider: Decider(state, command, change, refusal),
) -> Storage(state, command, change) {
  let slot = unique()
  Storage(
    load: fn(turn, _need) {
      use MemoryTurn(keeper, context, partition, tx) <- result.try(
        memory_turn(storage.native(turn))
        |> result.replace_error(LoadFailed("not a memory backend's turn")),
      )
      case
        process.call_forever(keeper, Value(#(context, partition), slot, tx, _))
      {
        Some(value) -> Ok(from_dynamic(value))
        None -> Ok(initial)
      }
    },
    save: fn(turn, state, changes) {
      use MemoryTurn(keeper, context, partition, tx) <- result.try(
        memory_turn(storage.native(turn))
        |> result.replace_error(SaveFailed("not a memory backend's turn")),
      )
      case tx {
        None -> Error(SaveFailed("a query cannot save"))
        Some(tx) -> {
          let after = list.fold(changes, state, decider.evolve)
          process.call_forever(keeper, Stage(
            #(context, partition),
            tx,
            slot,
            to_dynamic(after),
            _,
          ))
          |> result.replace_error(SaveFailed(
            "the turn no longer holds its partition",
          ))
        }
      }
    },
  )
}

fn turn(
  keeper: Subject(Message),
  context: Name,
  partition: Partition,
  work: fn(Session) -> #(Ending, Dynamic),
) -> Result(Dynamic, Failure) {
  let key = #(context, partition)
  case
    rescue(fn() { process.call_forever(keeper, Begin(key, process.self(), _)) })
  {
    Error(reason) -> Error(StoreDown(reason))
    Ok(tx) -> {
      let session =
        Session(
          native: to_dynamic(MemoryTurn(keeper, context, partition, Some(tx))),
          recorded: fn(id) {
            rescue(fn() { process.call_forever(keeper, Recorded(key, id, _)) })
            |> result.map_error(StoreDown)
          },
        )
      case rescue(fn() { work(session) }) {
        Ok(#(ending, carried)) ->
          case
            rescue(fn() {
              process.call_forever(keeper, End(key, tx, ending, _))
            })
          {
            Ok(Ok(Nil)) -> Ok(carried)
            Ok(Error(Nil)) -> Error(StoreDown("the turn lost its partition"))
            Error(reason) -> Error(StoreDown(reason))
          }
        Error(reason) -> {
          let _ =
            rescue(fn() {
              process.call_forever(keeper, End(key, tx, Rollback, _))
            })
          Error(TurnCrashed(reason))
        }
      }
    }
  }
}

// The keeper: the backend's one process.

type Key =
  #(Name, Partition)

/// The handle a memory backend gives as its own.
type MemoryBackend {
  MemoryBackend(keeper: Subject(Message))
}

/// The handle a memory backend gives a turn (`tx` set) or a query.
type MemoryTurn {
  MemoryTurn(
    keeper: Subject(Message),
    context: Name,
    partition: Partition,
    tx: Option(Int),
  )
}

/// What one partition holds.
type Kept {
  Kept(
    recorded: Dict(Id, Record),
    lines: List(Line),
    timers: Dict(String, Timer),
    values: Dict(Int, Dynamic),
  )
}

fn empty() -> Kept {
  Kept(recorded: dict.new(), lines: [], timers: dict.new(), values: dict.new())
}

/// Who holds a partition, its transaction's staged values, and who waits
/// for it, in the order they asked.
type Held {
  Held(
    tx: Int,
    monitor: Monitor,
    staged: Dict(Int, Dynamic),
    waiting: List(#(Pid, Subject(Int))),
  )
}

type State {
  State(kept: Dict(Key, Kept), held: Dict(Key, Held), next_tx: Int)
}

type Message {
  Begin(key: Key, holder: Pid, reply: Subject(Int))
  Recorded(key: Key, id: Id, reply: Subject(Option(Record)))
  Value(key: Key, slot: Int, tx: Option(Int), reply: Subject(Option(Dynamic)))
  Stage(
    key: Key,
    tx: Int,
    slot: Int,
    value: Dynamic,
    reply: Subject(Result(Nil, Nil)),
  )
  End(key: Key, tx: Int, ending: Ending, reply: Subject(Result(Nil, Nil)))
  Get(key: Key, reply: Subject(Option(Kept)))
  Down(process.Down)
}

fn start_keeper() -> Subject(Message) {
  let assert Ok(started) =
    actor.new_with_initialiser(1000, fn(self) {
      actor.initialised(State(kept: dict.new(), held: dict.new(), next_tx: 1))
      |> actor.selecting(
        process.new_selector()
        |> process.select(self)
        |> process.select_monitors(Down),
      )
      |> actor.returning(self)
      |> Ok
    })
    |> actor.on_message(handle)
    |> actor.start
    as "the memory backend's process did not start"
  started.data
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Begin(key, holder, reply) ->
      case dict.get(state.held, key) {
        Error(Nil) -> actor.continue(grant(state, key, [#(holder, reply)]))
        Ok(held) -> {
          let waiting = list.append(held.waiting, [#(holder, reply)])
          let held = dict.insert(state.held, key, Held(..held, waiting:))
          actor.continue(State(..state, held:))
        }
      }
    Recorded(key, id, reply) -> {
      process.send(
        reply,
        kept(state, key).recorded |> dict.get(id) |> option.from_result,
      )
      actor.continue(state)
    }
    Value(key, slot, tx, reply) -> {
      let staged = case tx, dict.get(state.held, key) {
        Some(tx), Ok(held) if held.tx == tx -> dict.get(held.staged, slot)
        _, _ -> Error(Nil)
      }
      let value = case staged {
        Ok(value) -> Ok(value)
        Error(Nil) -> dict.get(kept(state, key).values, slot)
      }
      process.send(reply, option.from_result(value))
      actor.continue(state)
    }
    Stage(key, tx, slot, value, reply) ->
      case dict.get(state.held, key) {
        Ok(held) if held.tx == tx -> {
          process.send(reply, Ok(Nil))
          let staged = dict.insert(held.staged, slot, value)
          let held = dict.insert(state.held, key, Held(..held, staged:))
          actor.continue(State(..state, held:))
        }
        _ -> {
          process.send(reply, Error(Nil))
          actor.continue(state)
        }
      }
    End(key, tx, ending, reply) ->
      case dict.get(state.held, key) {
        Ok(held) if held.tx == tx -> {
          process.send(reply, Ok(Nil))
          let state = case ending {
            Rollback -> state
            Commit(record, lines, timers) -> {
              let before = kept(state, key)
              let after =
                Kept(
                  recorded: dict.insert(before.recorded, record.id, record),
                  lines: list.reverse(lines) |> list.append(before.lines),
                  timers: list.fold(timers, before.timers, change_timer),
                  values: dict.merge(before.values, held.staged),
                )
              State(..state, kept: dict.insert(state.kept, key, after))
            }
          }
          actor.continue(release(state, key))
        }
        _ -> {
          process.send(reply, Error(Nil))
          actor.continue(state)
        }
      }
    Get(key, reply) -> {
      process.send(reply, dict.get(state.kept, key) |> option.from_result)
      actor.continue(state)
    }
    Down(process.ProcessDown(monitor:, ..)) ->
      dict.to_list(state.held)
      |> list.filter(fn(one) { { one.1 }.monitor == monitor })
      |> list.fold(state, fn(state, one) { release(state, one.0) })
      |> actor.continue
    Down(process.PortDown(..)) -> actor.continue(state)
  }
}

fn kept(state: State, key: Key) -> Kept {
  dict.get(state.kept, key) |> result.unwrap(empty())
}

fn change_timer(
  timers: Dict(String, Timer),
  change: TimerChange,
) -> Dict(String, Timer) {
  case change {
    backend.Arm(key, due, body, cause) ->
      dict.insert(timers, key, Timer(key:, due:, body:, cause:, status: Armed))
    backend.Disarm(key) ->
      case dict.get(timers, key) {
        Ok(timer) -> dict.insert(timers, key, Timer(..timer, status: Disarmed))
        Error(Nil) -> timers
      }
  }
}

/// The partition is free: the next waiter still alive takes it.
fn release(state: State, key: Key) -> State {
  case dict.get(state.held, key) {
    Error(Nil) -> state
    Ok(held) -> {
      process.demonitor_process(held.monitor)
      grant(state, key, held.waiting)
    }
  }
}

fn grant(state: State, key: Key, waiting: List(#(Pid, Subject(Int)))) -> State {
  case waiting {
    [] -> State(..state, held: dict.delete(state.held, key))
    [#(holder, reply), ..rest] ->
      case process.is_alive(holder) {
        False -> grant(state, key, rest)
        True -> {
          // Its end, however it ends, lets the partition go.
          let monitor = process.monitor(holder)
          let tx = state.next_tx
          process.send(reply, tx)
          let held = Held(tx:, monitor:, staged: dict.new(), waiting: rest)
          State(
            ..state,
            held: dict.insert(state.held, key, held),
            next_tx: tx + 1,
          )
        }
      }
  }
}

// Foreign functions.

@external(erlang, "canton_ffi", "identity")
fn to_dynamic(value: a) -> Dynamic

/// Read back a value this module stored under the slot of the storage
/// that reads it: the slot is unique to one storage, so the type is the
/// one it was stored as.
@external(erlang, "canton_ffi", "identity")
fn from_dynamic(value: Dynamic) -> a

@external(erlang, "canton_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)

@external(erlang, "canton_ffi", "unique")
fn unique() -> Int

@external(erlang, "canton_ffi", "new_cell")
fn new_cell(value: Int) -> Cell

@external(erlang, "canton_ffi", "cell_get")
fn cell_get(cell: Cell) -> Int

@external(erlang, "canton_ffi", "cell_set")
fn cell_set(cell: Cell, value: Int) -> Nil

@external(erlang, "canton_ffi", "memory_turn")
fn memory_turn(native: Dynamic) -> Result(MemoryTurn, Nil)

@external(erlang, "canton_ffi", "memory_backend")
fn memory_backend(native: Dynamic) -> Result(MemoryBackend, Nil)
