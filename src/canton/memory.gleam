//// The memory backend: everything a turn writes kept as values by one
//// process, with the same promises as any backend (see `canton/backend`).
//// For tests and the simulation. Time comes from a manual `Clock`; nothing
//// here reads the wall clock, sleeps, or starts a timer.

import canton/backend.{
  type Backend, type Due, type Ending, type Failure, type Head, type Line,
  type Reading, type Record, type Session, type Stored, type Timer,
  type TimerChange, Armed, Backend, Commit, Disarmed, Due, Fired, Head, Rollback,
  Session, StoreDown, Stored, Timer, TurnCrashed,
}
import canton/contract.{type Id, type Name, type Partition}
import canton/storage.{type Storage, LoadFailed, SaveFailed, Storage}
import canton/work.{
  type LineId, type TimerId, type Track, type Work, Deliver, Fire, LineId, Open,
  Perform, TimerId,
}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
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
    kind:,
    now: fn() { now(clock) },
    // Nothing to install: the keeper holds everything.
    installation: fn(_) { Ok(backend.Installed) },
    turn: fn(context, partition, work) {
      turn(keeper, context, partition, work)
    },
    query: fn(context, partition) {
      to_dynamic(MemoryTurn(keeper, context, partition, None))
    },
    recorded: fn(context, partition, id) {
      ask(keeper, Recorded(#(context, partition), id, _))
    },
    heads: fn(reading, partition) { ask(keeper, Heads(reading, partition, _)) },
    advance: fn(reader, line) { ask(keeper, Advance(reader, line, _)) },
    line: fn(id) { ask(keeper, LineOf(id, _)) },
    due: fn(context, at) { ask(keeper, DueAt(context, at, _)) },
    track: fn(work) { ask(keeper, TrackOf(work, _)) },
    keep_track: fn(work, track) { ask(keeper, KeepTrack(work, track, _)) },
    pass_over: fn(work, track, owed) {
      ask(keeper, PassOver(work, track, owed, _))
    },
    set_aside: fn() { ask(keeper, SetAside) },
    unread: fn(source, readers) { ask(keeper, Unread(source, readers, _)) },
    contents: fn(context, partition) {
      ask(keeper, ContentsOf(context, partition, _))
    },
  )
}

/// Ask the keeper; a keeper that is gone is a store that is down.
fn ask(
  keeper: Subject(Message),
  message: fn(Subject(a)) -> Message,
) -> Result(a, Failure) {
  rescue(fn() { process.call_forever(keeper, message) })
  |> result.map_error(StoreDown)
}

/// Stop the process that keeps a memory backend's data: everything it held
/// is gone, and every operation on it after this fails as a store that is
/// down. For a driver that makes many backends one after another, as the
/// simulation does, so that they do not pile up.
pub fn stop(backend: Backend) -> Result(Nil, NotMemory) {
  use MemoryBackend(keeper) <- result.map(
    memory_backend(backend.native) |> result.replace_error(NotMemory),
  )
  let _ = rescue(fn() { process.call_forever(keeper, Stop) })
  Nil
}

/// What one partition of one context holds outside its storage: what is
/// needed to check what its turns wrote.
pub type Snapshot {
  Snapshot(
    /// Each command id recorded, in the order of their ids' keys.
    recorded: List(Record),
    /// The outbox lines, in the order they were written.
    lines: List(Line),
    /// The timer rows, in the order of their commands.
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
        string.compare(contract.id_key(a.id), contract.id_key(b.id))
      }),
    lines: list.reverse(kept.lines)
      |> list.map(fn(stored) { backend.Line(stored.cause, stored.message) }),
    timers: dict.values(kept.timers)
      |> list.sort(fn(a, b) { string.compare(a.command, b.command) }),
  )
}

/// The kind of the memory backend and of its storage.
pub const kind = "memory"

/// A storage holding each partition's state as a value in the memory
/// backend, `initial` until a turn saves one: `save` keeps the state the
/// turn's changes lead to. Only a memory backend's turns can load or save
/// it.
///
/// Each call makes a store of its own: two systems on one backend share a
/// context's state only when they share this storage, as two systems
/// started from one plan do.
pub fn storage(initial: state) -> Storage(state, command, change) {
  let slot = unique()
  Storage(
    runs_on: kind,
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
    save: fn(turn, changed: storage.Changed(state, change)) {
      use MemoryTurn(keeper, context, partition, tx) <- result.try(
        memory_turn(storage.native(turn))
        |> result.replace_error(SaveFailed("not a memory backend's turn")),
      )
      case tx {
        None -> Error(SaveFailed("a query cannot save"))
        Some(tx) -> {
          process.call_forever(keeper, Stage(
            #(context, partition),
            tx,
            slot,
            to_dynamic(changed.after),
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
          recorded: fn(id) { ask(keeper, Recorded(key, id, _)) },
          timer: fn(timer) { ask(keeper, TimerRow(key, timer, _)) },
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
    /// The lines, the last written first.
    lines: List(Stored),
    /// How many lines were written.
    written: Int,
    timers: Dict(String, Timer),
    values: Dict(Int, Dynamic),
  )
}

fn empty() -> Kept {
  Kept(
    recorded: dict.new(),
    lines: [],
    written: 0,
    timers: dict.new(),
    values: dict.new(),
  )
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
  State(
    kept: Dict(Key, Kept),
    held: Dict(Key, Held),
    next_tx: Int,
    /// Each reading context's next line, per source partition: by reader,
    /// source context and partition.
    places: Dict(#(Name, Name, Partition), Int),
    /// What is recorded of each piece of work, with when it was recorded.
    tracks: Dict(Work, #(Int, Track)),
    /// How many tracks were recorded: the order of `set_aside`.
    recorded: Int,
  )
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
  TimerRow(key: Key, timer: String, reply: Subject(Option(Timer)))
  Heads(
    reading: Reading,
    partition: Option(Partition),
    reply: Subject(List(Head)),
  )
  Advance(reader: Name, line: LineId, reply: Subject(Nil))
  LineOf(id: LineId, reply: Subject(Option(Stored)))
  DueAt(context: Name, at: Timestamp, reply: Subject(List(Due)))
  TrackOf(work: Work, reply: Subject(Option(Track)))
  KeepTrack(work: Work, track: Track, reply: Subject(Nil))
  PassOver(
    work: Work,
    track: Track,
    owed: Option(backend.Owed),
    reply: Subject(Nil),
  )
  SetAside(reply: Subject(List(#(Work, Track))))
  Unread(source: Name, readers: List(Name), reply: Subject(List(Stored)))
  ContentsOf(
    context: Name,
    partition: Option(Partition),
    reply: Subject(List(backend.Contents)),
  )
  Stop(reply: Subject(Nil))
  Down(process.Down)
}

fn start_keeper() -> Subject(Message) {
  let assert Ok(started) =
    actor.new_with_initialiser(1000, fn(self) {
      actor.initialised(State(
        kept: dict.new(),
        held: dict.new(),
        next_tx: 1,
        places: dict.new(),
        tracks: dict.new(),
        recorded: 0,
      ))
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
              let root = backend.root_of(key.0, key.1, record)
              let #(stored, written) =
                list.fold(lines, #(before.lines, before.written), fn(acc, line) {
                  let seq = acc.1 + 1
                  let id = LineId(of: key.0, partition: key.1, seq:)
                  #([Stored(id, line.cause, root, line.message), ..acc.0], seq)
                })
              let after =
                Kept(
                  recorded: dict.insert(before.recorded, record.id, record),
                  lines: stored,
                  written:,
                  timers: list.fold(timers, before.timers, fn(timers, change) {
                    change_timer(timers, change, root)
                  }),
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
    TimerRow(key, timer, reply) -> {
      process.send(
        reply,
        kept(state, key).timers |> dict.get(timer) |> option.from_result,
      )
      actor.continue(state)
    }
    Heads(reading, partition, reply) -> {
      let heads =
        partitions_of(state, reading.source, partition)
        |> list.filter_map(fn(one) {
          let #(partition, kept) = one
          let place =
            dict.get(state.places, #(reading.reader, reading.source, partition))
            |> result.unwrap(1)
          list.reverse(kept.lines)
          |> list.find(fn(line) {
            line.id.seq >= place && backend.reads(reading, line.message)
          })
          |> result.map(fn(line) {
            let work = backend.work_of(reading.reader, line)
            Head(line:, track: track_of(state, work))
          })
        })
      process.send(reply, heads)
      actor.continue(state)
    }
    LineOf(id, reply) -> {
      kept(state, #(id.of, id.partition)).lines
      |> list.find(fn(line) { line.id == id })
      |> option.from_result
      |> process.send(reply, _)
      actor.continue(state)
    }
    Advance(reader, line, reply) -> {
      process.send(reply, Nil)
      actor.continue(move_place(state, reader, line))
    }
    DueAt(context, at, reply) -> {
      let due =
        partitions_of(state, context, None)
        |> list.flat_map(fn(one) {
          let #(partition, kept) = one
          dict.values(kept.timers)
          |> list.filter(fn(timer) {
            timer.status == Armed
            && timestamp.compare(timer.due, at) != order.Gt
          })
          |> list.map(fn(timer) {
            let id =
              TimerId(context, partition, timer.command, timer.generation)
            Due(id, timer.due, track_of(state, Fire(id)))
          })
        })
        |> list.sort(fn(a, b) {
          timestamp.compare(a.due, b.due)
          |> order.break_tie(string.compare(
            contract.partition_text(a.timer.partition),
            contract.partition_text(b.timer.partition),
          ))
          |> order.break_tie(string.compare(a.timer.command, b.timer.command))
        })
      process.send(reply, due)
      actor.continue(state)
    }
    TrackOf(work, reply) -> {
      process.send(reply, track_of(state, work))
      actor.continue(state)
    }
    KeepTrack(work, track, reply) -> {
      process.send(reply, Nil)
      actor.continue(record_track(state, work, track))
    }
    // One message to the one process: both or neither.
    PassOver(work, track, owed, reply) -> {
      process.send(reply, Nil)
      let state = case work {
        Deliver(reader, line) -> move_place(state, reader, line)
        Perform(call) -> move_place(state, call.of, call)
        Fire(timer) -> spend_timer(state, timer)
      }
      let state = case work, owed {
        Deliver(reader, _), Some(backend.Owed(partition:, line:, root:)) -> {
          let key = #(reader, partition)
          let before = kept(state, key)
          let seq = before.written + 1
          let id = LineId(of: reader, partition:, seq:)
          let after =
            Kept(
              ..before,
              lines: [
                Stored(id, line.cause, root, line.message),
                ..before.lines
              ],
              written: seq,
            )
          State(..state, kept: dict.insert(state.kept, key, after))
        }
        _, _ -> state
      }
      actor.continue(record_track(state, work, track))
    }
    SetAside(reply) -> {
      dict.to_list(state.tracks)
      |> list.filter(fn(one) { one.1.1.status != Open })
      |> list.sort(fn(a, b) { int.compare(a.1.0, b.1.0) })
      |> list.map(fn(one) { #(one.0, one.1.1) })
      |> process.send(reply, _)
      actor.continue(state)
    }
    Unread(source, readers, reply) -> {
      partitions_of(state, source, None)
      |> list.flat_map(fn(one) {
        list.reverse({ one.1 }.lines)
        |> list.filter(fn(line) { backend.unread_by(readers, line.message) })
      })
      |> process.send(reply, _)
      actor.continue(state)
    }
    ContentsOf(context, partition, reply) -> {
      partitions_of(state, context, partition)
      |> list.map(fn(one) {
        let #(partition, kept) = one
        backend.Contents(
          partition:,
          lines: list.reverse(kept.lines),
          timers: dict.values(kept.timers)
            |> list.sort(fn(a, b) { string.compare(a.command, b.command) }),
        )
      })
      |> process.send(reply, _)
      actor.continue(state)
    }
    Stop(reply) -> {
      process.send(reply, Nil)
      actor.stop()
    }
    Down(process.ProcessDown(monitor:, ..)) ->
      dict.to_list(state.held)
      |> list.filter(fn(one) { { one.1 }.monitor == monitor })
      |> list.fold(state, fn(state, one) { release(state, one.0) })
      |> actor.continue
    Down(process.PortDown(..)) -> actor.continue(state)
  }
}

fn move_place(state: State, reader: Name, line: LineId) -> State {
  let place = #(reader, line.of, line.partition)
  let places =
    dict.upsert(state.places, place, fn(next) {
      int.max(option.unwrap(next, 1), line.seq + 1)
    })
  State(..state, places:)
}

fn spend_timer(state: State, timer: TimerId) -> State {
  let key = #(timer.of, timer.partition)
  let before = kept(state, key)
  case dict.get(before.timers, timer.command) {
    Ok(row) if row.status == Armed && row.generation == timer.generation -> {
      let timers =
        dict.insert(before.timers, timer.command, Timer(..row, status: Fired))
      State(
        ..state,
        kept: dict.insert(state.kept, key, Kept(..before, timers:)),
      )
    }
    _ -> state
  }
}

fn record_track(state: State, work: Work, track: Track) -> State {
  let recorded = state.recorded + 1
  let tracks = dict.insert(state.tracks, work, #(recorded, track))
  State(..state, tracks:, recorded:)
}

fn kept(state: State, key: Key) -> Kept {
  dict.get(state.kept, key) |> result.unwrap(empty())
}

/// The partitions of `context` that hold anything (or only `only`), in the
/// order of their keys.
fn partitions_of(
  state: State,
  context: Name,
  only: Option(Partition),
) -> List(#(Partition, Kept)) {
  dict.to_list(state.kept)
  |> list.filter_map(fn(one) {
    let #(#(of, partition), kept) = one
    case of == context, only {
      True, None -> Ok(#(partition, kept))
      True, Some(only) if only == partition -> Ok(#(partition, kept))
      _, _ -> Error(Nil)
    }
  })
  |> list.sort(fn(a, b) {
    string.compare(contract.partition_text(a.0), contract.partition_text(b.0))
  })
}

fn track_of(state: State, work: Work) -> Option(Track) {
  dict.get(state.tracks, work)
  |> result.map(fn(one) { one.1 })
  |> option.from_result
}

fn change_timer(
  timers: Dict(String, Timer),
  change: TimerChange,
  root: work.Root,
) -> Dict(String, Timer) {
  case change {
    backend.Arm(command, due) -> {
      let generation = case dict.get(timers, command) {
        Ok(timer) -> timer.generation + 1
        Error(Nil) -> 1
      }
      dict.insert(
        timers,
        command,
        Timer(command:, due:, generation:, status: Armed, root:),
      )
    }
    backend.Disarm(command) ->
      case dict.get(timers, command) {
        Ok(timer) ->
          dict.insert(timers, command, Timer(..timer, status: Disarmed))
        Error(Nil) -> timers
      }
    backend.Spend(command, generation) ->
      case dict.get(timers, command) {
        Ok(timer) if timer.status == Armed && timer.generation == generation ->
          dict.insert(timers, command, Timer(..timer, status: Fired))
        _ -> timers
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
