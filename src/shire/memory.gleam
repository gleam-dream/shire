//// The memory backend: everything a turn writes kept as values by one
//// process, with the same promises as any backend (see `shire/backend`).
//// For tests and the simulation. Time comes from a manual `Clock`; nothing
//// here reads the wall clock, sleeps, or starts a timer.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/otp/actor
import gleam/result
import gleam/set
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import shire/backend.{
  type Backend, type Candidate, type Claim, type Ending, type Entry,
  type Failure, type Guard, type Line, type Mark, type Reading, type Record,
  type Schedule, type Session, type Stored, type Timer, type TimerChange,
  type Walked, Armed, Backend, Begun, Candidate, Commit, Disarmed, Fired, Free,
  Mark, Parked, Paused, Pending, Rollback, Seen, Session, StoreDown, Stored,
  Timer, TurnCrashed, Walked,
}
import shire/contract.{type Id, type Name, type Partition}
import shire/storage.{type Storage, LoadFailed, SaveFailed, Storage}
import shire/work.{
  type LineId, type TimerId, type Track, type Work, Deliver, Fire, LineId, Open,
  TimerId, Track,
}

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
    document:,
    // Nothing to install: the keeper holds everything.
    installation: fn(_) { Ok(backend.Installed) },
    turn: fn(state_machine, partition, entry, work) {
      turn(keeper, state_machine, partition, entry, work)
    },
    // The partition as committed, all of one moment: its state, its
    // count of turns and its armed timers, taken from the keeper at once.
    query: fn(state_machine, partition, read) {
      use kept <- result.map(ask(keeper, Get(#(state_machine, partition), _)))
      let kept = option.unwrap(kept, empty())
      let frozen =
        MemoryTurn(keeper, state_machine, partition, None, Some(kept.value))
      #(
        read(to_dynamic(frozen)),
        backend.Standing(
          turns: kept.turns,
          armed: dict.values(kept.timers)
            |> list.filter(fn(timer) { timer.status == Armed })
            |> list.sort(fn(a, b) { string.compare(a.signal, b.signal) }),
          owed: kept.owed,
        ),
      )
    },
    recorded: fn(state_machine, partition, id) {
      ask(keeper, Recorded(#(state_machine, partition), id, _))
    },
    survey: fn(reader, sources, at_most, claim) {
      ask(keeper, SurveyOf(reader, sources, at_most, claim, _))
    },
    walk: fn(source, readings, limit) {
      ask(keeper, Walk(source, readings, limit, _))
    },
    frontier: fn(_source) { ask(keeper, Frontier) },
    starts: fn(reader, edges) { ask(keeper, Starts(reader, edges, _)) },
    note: fn(reader, walked, claim) {
      ask(keeper, Note(reader, walked, claim, _))
    },
    heads: fn(source, places) { ask(keeper, HeadsOf(source, places, _)) },
    claim: fn(reader, works, claim) {
      ask(keeper, ClaimFor(reader, works, claim, _))
    },
    advance: fn(reader, line) { ask(keeper, Advance(reader, line, _)) },
    offered: fn(reader, line, at) { ask(keeper, Offered(reader, line, at, _)) },
    begin_call: fn(reader, line, claim) {
      ask(keeper, BeginCall(reader, line, claim, _))
    },
    release: fn(reader, holder) { ask(keeper, Release(reader, holder, _)) },
    places: fn(reader, source) { ask(keeper, PlacesOf(reader, source, _)) },
    line: fn(id) { ask(keeper, LineOf(id, _)) },
    next_wake: fn(state_machines, claim) {
      ask(keeper, NextWake(state_machines, claim, _))
    },
    watched: fn(reader) { ask(keeper, WatchedOf(reader, _)) },
    first_after: fn(source, marks) { ask(keeper, FirstAfter(source, marks, _)) },
    track: fn(work) { ask(keeper, TrackOf(work, _)) },
    keep_track: fn(work, track) { ask(keeper, KeepTrack(work, track, _)) },
    unpark: fn(work, track) { ask(keeper, Unpark(work, track, _)) },
    pass_over: fn(work, track, owed) {
      case owed {
        None -> ask(keeper, PassOver(work, track, owed, _))
        // The partition that owes the answer is held first, as a turn of
        // it holds it.
        Some(backend.Owed(partition:, ..)) ->
          holding(keeper, #(owner(work), partition), fn() {
            ask(keeper, PassOver(work, track, owed, _))
          })
      }
    },
    set_aside: fn() { ask(keeper, SetAside) },
    unread: fn(source, readers) { ask(keeper, Unread(source, readers, _)) },
    contents: fn(state_machine, partition) {
      ask(keeper, ContentsOf(state_machine, partition, _))
    },
    owed: fn(state_machine) { ask(keeper, OwedOf(state_machine, _)) },
  )
}

/// `act`, run while the caller holds the partition `key`, as a turn holds
/// it: begun once every turn before it ended, ended without writing
/// anything of its own.
fn holding(
  keeper: Subject(Message),
  key: Key,
  act: fn() -> Result(a, Failure),
) -> Result(a, Failure) {
  case
    rescue(fn() {
      process.call_forever(keeper, Begin(
        key,
        backend.Unguarded,
        process.self(),
        _,
      ))
    })
  {
    Error(reason) -> Error(StoreDown(reason))
    Ok(Error(Nil)) -> Error(StoreDown("the partition was not held"))
    Ok(Ok(tx)) -> {
      let done = act()
      let _ =
        rescue(fn() {
          process.call_forever(keeper, End(
            key,
            tx,
            Rollback,
            backend.Unguarded,
            _,
          ))
        })
      done
    }
  }
}

/// The state machine whose store keeps a piece of work.
fn owner(work: Work) -> Name {
  case work {
    Deliver(reader, _) -> reader
    work.Call(call) -> call.of
    Fire(timer) -> timer.of
  }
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

/// What one partition of one state machine holds outside its storage: what is
/// needed to check what its turns wrote.
pub type Snapshot {
  Snapshot(
    /// Each turn's id recorded, in the order of their ids' keys.
    recorded: List(Record),
    /// The outbox lines, in the order they were written, each in its
    /// chain.
    lines: List(#(Line, work.Chain)),
    /// The timer rows, in the order of their signals.
    timers: List(Timer),
  )
}

/// The backend is not a memory backend.
pub type NotMemory {
  NotMemory
}

/// What `partition` of `state_machine` holds in a memory backend.
pub fn snapshot(
  of backend: Backend,
  state_machine state_machine: Name,
  partition partition: Partition,
) -> Result(Snapshot, NotMemory) {
  use MemoryBackend(keeper) <- result.map(
    memory_backend(backend.native) |> result.replace_error(NotMemory),
  )
  let kept =
    process.call_forever(keeper, Get(#(state_machine, partition), _))
    |> option.unwrap(empty())
  Snapshot(
    recorded: dict.values(kept.recorded)
      |> list.sort(fn(a, b) {
        string.compare(contract.id_key(a.id), contract.id_key(b.id))
      }),
    lines: list.reverse(kept.lines)
      |> list.map(fn(one) { #(backend.Line(one.cause, one.message), one.chain) }),
    timers: dict.values(kept.timers)
      |> list.sort(fn(a, b) { string.compare(a.signal, b.signal) }),
  )
}

/// The kind of the memory backend and of its storage.
pub const kind = "memory"

/// A storage holding each partition's state as a value in the memory
/// backend, the state `initial` names for the partition until a turn
/// saves one: `save` keeps the state the
/// turn's changes lead to. Only a memory backend's turns can load or save
/// it.
///
/// The state is the backend's, kept under the state machine's name and the
/// partition, as a database's storage keeps it in the state machine's tables:
/// every system on one backend, from one plan or from a plan built again, reads
/// what a state machine of that name saved there. A state machine's state has
/// one type: two state machines of one name on one backend with states of
/// different types are a defect of the caller.
pub fn storage(
  initial initial: fn(Partition) -> state,
) -> Storage(state, command, change) {
  Storage(
    runs_on: kind,
    load: fn(turn, _need) {
      use value <- result.map(value_of(storage.native(turn)))
      case value {
        Some(value) -> from_dynamic(value)
        None -> initial(storage.partition(turn))
      }
    },
    save: fn(turn, changed: storage.Changed(state, change)) {
      stage(storage.native(turn), to_dynamic(changed.after))
    },
  )
}

/// The document of the partition of a memory backend's turn or query: the
/// text kept as the partition's value, staged in the turn as a state is.
fn document(native: Dynamic) -> storage.Document {
  storage.Document(
    read: fn() {
      use value <- result.map(value_of(native))
      option.map(value, from_dynamic)
    },
    writable: case memory_turn(native) {
      Ok(MemoryTurn(tx: Some(_), ..)) -> True
      _ -> False
    },
    write: fn(text: String) { stage(native, to_dynamic(text)) },
  )
}

/// The value a partition keeps, as the turn or query with the handle
/// `native` sees it.
fn value_of(native: Dynamic) -> Result(Option(Dynamic), storage.LoadError) {
  use MemoryTurn(keeper, state_machine, partition, tx, frozen) <- result.map(
    memory_turn(native)
    |> result.replace_error(LoadFailed("not a memory backend's turn")),
  )
  case frozen {
    Some(value) -> value
    None ->
      process.call_forever(keeper, Value(#(state_machine, partition), tx, _))
  }
}

/// Stage `value` as the partition's, in the turn with the handle `native`.
fn stage(native: Dynamic, value: Dynamic) -> Result(Nil, storage.SaveError) {
  use MemoryTurn(keeper, state_machine, partition, tx, _) <- result.try(
    memory_turn(native)
    |> result.replace_error(SaveFailed("not a memory backend's turn")),
  )
  case tx {
    None -> Error(SaveFailed("a query cannot save"))
    Some(tx) ->
      process.call_forever(keeper, Stage(
        #(state_machine, partition),
        tx,
        value,
        _,
      ))
      |> result.replace_error(SaveFailed(
        "the turn no longer holds its partition",
      ))
  }
}

fn turn(
  keeper: Subject(Message),
  state_machine: Name,
  partition: Partition,
  entry: Entry,
  work: fn(Session) -> #(Ending, Dynamic),
) -> Result(Dynamic, backend.TurnFailure) {
  let key = #(state_machine, partition)
  case
    rescue(fn() {
      process.call_forever(keeper, Begin(key, entry.guard, process.self(), _))
    })
  {
    Error(reason) -> Error(backend.Unanswered(reason))
    Ok(Error(Nil)) -> Error(backend.NotOffered)
    Ok(Ok(tx)) ->
      case ask(keeper, Opened(key, entry.id, _)) {
        // The keeper is gone, and the turn with it.
        Error(failure) -> Error(backend.Unanswered(failure.reason))
        Ok(#(record, timers)) ->
          opened(keeper, key, tx, entry, record, timers, work)
      }
  }
}

/// A turn whose lock is taken as `tx`, its session's reads done.
fn opened(
  keeper: Subject(Message),
  key: Key,
  tx: Int,
  entry: Entry,
  record: Option(Record),
  timers: List(Timer),
  work: fn(Session) -> #(Ending, Dynamic),
) -> Result(Dynamic, backend.TurnFailure) {
  let #(state_machine, partition) = key
  let session =
    Session(
      native: to_dynamic(MemoryTurn(
        keeper,
        state_machine,
        partition,
        Some(tx),
        None,
      )),
      record:,
      timers:,
      owed: fn() {
        ask(keeper, Get(key, _))
        |> result.map(fn(kept) {
          option.map(kept, fn(kept) { kept.owed }) |> option.unwrap([])
        })
      },
    )
  case rescue(fn() { work(session) }) {
    Ok(#(ending, carried)) ->
      case
        rescue(fn() {
          process.call_forever(keeper, End(key, tx, ending, entry.guard, _))
        })
      {
        Ok(Ok(Nil)) -> Ok(carried)
        Ok(Error(Nil)) ->
          Error(backend.Unanswered("the turn lost its partition"))
        Error(reason) -> Error(backend.Unanswered(reason))
      }
    Error(reason) -> {
      let _ =
        rescue(fn() {
          process.call_forever(keeper, End(
            key,
            tx,
            Rollback,
            backend.Unguarded,
            _,
          ))
        })
      Error(TurnCrashed(reason))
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

/// The handle a memory backend gives a turn (`tx` set) or a query, which
/// reads the state it was given (`frozen`), of the moment of the query.
type MemoryTurn {
  MemoryTurn(
    keeper: Subject(Message),
    state_machine: Name,
    partition: Partition,
    tx: Option(Int),
    frozen: Option(Option(Dynamic)),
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
    /// How many turns committed.
    turns: Int,
    timers: Dict(String, Timer),
    /// The state its storage saved, if it saved one.
    value: Option(Dynamic),
    /// The answers it owes, in the order owed.
    owed: List(backend.Owing),
  )
}

fn empty() -> Kept {
  Kept(
    recorded: dict.new(),
    lines: [],
    written: 0,
    turns: 0,
    timers: dict.new(),
    value: None,
    owed: [],
  )
}

/// A reader's place in one partition of one source: the next line it has
/// not passed, the last line noted that it reads, the head recorded by
/// `offer`, and how the head is scheduled.
type Place {
  Place(
    next: Int,
    upto: Int,
    head: Option(Int),
    schedule: Schedule,
    /// Since when the place has been behind.
    behind_since: Option(Timestamp),
  )
}

/// An outside call's row: when its line was written, and where the call
/// stands.
type Calling {
  Calling(at: Timestamp, state: backend.CallState)
}

/// Who holds a partition, its transaction's staged value, and who waits
/// for it, in the order they asked.
type Held {
  Held(
    tx: Int,
    monitor: Monitor,
    staged: Option(Dynamic),
    waiting: List(#(Pid, Guard, Subject(Result(Int, Nil)))),
  )
}

type State {
  State(
    kept: Dict(Key, Kept),
    held: Dict(Key, Held),
    next_tx: Int,
    /// How many commits wrote lines: the order lines are scanned in.
    stamp: Int,
    /// Each reading state machine's scan mark in each source.
    marks: Dict(#(Name, Name), Mark),
    /// Where each edge of each reading state machine starts: by reader, source
    /// and kind.
    edges: Dict(#(Name, Name, String), Mark),
    /// Each reading state machine's place, per source partition: by reader,
    /// source state machine and partition.
    places: Dict(#(Name, Name, Partition), Place),
    /// How each timer is scheduled: by state machine, partition and signal.
    schedules: Dict(#(Name, Partition, String), Schedule),
    /// Each outside call's row: by state machine, partition and the call's
    /// line.
    calls: Dict(#(Name, Partition, Int), Calling),
    /// What is recorded of each piece of work, with when it was recorded.
    tracks: Dict(Work, #(Int, Track)),
    /// How many tracks were recorded: the order of `set_aside`.
    recorded: Int,
  )
}

type Message {
  Begin(key: Key, guard: Guard, holder: Pid, reply: Subject(Result(Int, Nil)))
  Recorded(key: Key, id: Id, reply: Subject(Option(Record)))
  Value(key: Key, tx: Option(Int), reply: Subject(Option(Dynamic)))
  Stage(key: Key, tx: Int, value: Dynamic, reply: Subject(Result(Nil, Nil)))
  End(
    key: Key,
    tx: Int,
    ending: Ending,
    guard: Guard,
    reply: Subject(Result(Nil, Nil)),
  )
  Get(key: Key, reply: Subject(Option(Kept)))
  Frontier(reply: Subject(Mark))
  Starts(
    reader: Name,
    edges: List(#(Name, String, Mark)),
    reply: Subject(List(#(Name, String, Mark))),
  )
  /// What a turn's session reads under the lock: the partition's record
  /// of `id` and its timer rows.
  Opened(key: Key, id: Id, reply: Subject(#(Option(Record), List(Timer))))
  SurveyOf(
    reader: Name,
    sources: List(Name),
    at_most: Int,
    claim: Claim,
    reply: Subject(backend.Survey),
  )
  WatchedOf(reader: Name, reply: Subject(backend.Watched))
  FirstAfter(
    source: Name,
    marks: List(Mark),
    reply: Subject(List(Option(Timestamp))),
  )
  Walk(
    source: Name,
    readings: List(#(Reading, Mark)),
    limit: Int,
    reply: Subject(List(Walked)),
  )
  Note(
    reader: Name,
    walked: List(Walked),
    claim: Claim,
    reply: Subject(List(Candidate)),
  )
  HeadsOf(
    source: Name,
    places: List(#(Reading, Candidate)),
    reply: Subject(List(#(Name, LineId))),
  )
  ClaimFor(
    reader: Name,
    works: List(Work),
    claim: Claim,
    reply: Subject(List(Work)),
  )
  Advance(reader: Name, line: LineId, reply: Subject(Bool))
  Offered(reader: Name, line: LineId, at: Timestamp, reply: Subject(Bool))
  BeginCall(
    reader: Name,
    line: LineId,
    claim: Claim,
    reply: Subject(backend.Beginning),
  )
  Release(reader: Name, holder: String, reply: Subject(Nil))
  PlacesOf(reader: Name, source: Name, reply: Subject(List(#(Partition, Int))))
  LineOf(id: LineId, reply: Subject(Option(Stored)))
  NextWake(
    state_machines: List(Name),
    claim: Claim,
    reply: Subject(Option(Timestamp)),
  )
  TrackOf(work: Work, reply: Subject(Option(Track)))
  KeepTrack(work: Work, track: Track, reply: Subject(Nil))
  Unpark(work: Work, track: Track, reply: Subject(Bool))
  PassOver(
    work: Work,
    track: Track,
    owed: Option(backend.Owed),
    reply: Subject(Bool),
  )
  SetAside(reply: Subject(List(#(Work, Track))))
  Unread(source: Name, readers: List(Name), reply: Subject(List(Stored)))
  ContentsOf(
    state_machine: Name,
    partition: Option(Partition),
    reply: Subject(List(backend.Contents)),
  )
  OwedOf(state_machine: Name, reply: Subject(List(#(Partition, backend.Owing))))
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
        stamp: 0,
        marks: dict.new(),
        edges: dict.new(),
        places: dict.new(),
        schedules: dict.new(),
        calls: dict.new(),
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
    Begin(key, guard, holder, reply) ->
      case dict.get(state.held, key) {
        Error(Nil) ->
          actor.continue(grant(state, key, [#(holder, guard, reply)]))
        Ok(held) -> {
          let waiting = list.append(held.waiting, [#(holder, guard, reply)])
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
    Value(key, tx, reply) -> {
      let staged = case tx, dict.get(state.held, key) {
        Some(tx), Ok(held) if held.tx == tx -> held.staged
        _, _ -> None
      }
      process.send(reply, option.or(staged, kept(state, key).value))
      actor.continue(state)
    }
    Stage(key, tx, value, reply) ->
      case dict.get(state.held, key) {
        Ok(held) if held.tx == tx -> {
          process.send(reply, Ok(Nil))
          let held =
            dict.insert(state.held, key, Held(..held, staged: Some(value)))
          actor.continue(State(..state, held:))
        }
        _ -> {
          process.send(reply, Error(Nil))
          actor.continue(state)
        }
      }
    End(key, tx, ending, guard, reply) ->
      case dict.get(state.held, key) {
        Ok(held) if held.tx == tx -> {
          process.send(reply, Ok(Nil))
          let passing = case guard {
            backend.Delivering(line:, ..) -> Some(line)
            _ -> None
          }
          let storing = case guard {
            backend.Storing(call) -> Some(call)
            _ -> None
          }
          // A firing that commits spends its instance: its work passed.
          let fired = case guard, ending {
            backend.Firing(timer:, ..), Commit(..) -> Some(Fire(timer))
            _, _ -> None
          }
          let state = case ending {
            Rollback -> state
            Seen -> pass(state, key.0, passing) |> done(storing)
            Commit(record, lines, timers, owes, settled) -> {
              let before = kept(state, key)
              let chain = backend.lines_chain(key.0, key.1, record)
              let stamp = state.stamp + 1
              // The answer lines of what it settles come after its own, each
              // in its ask's chain.
              let chained =
                list.append(
                  list.map(lines, fn(line) { #(line, chain) }),
                  list.filter_map(settled, fn(one) {
                    backend.settled_line(one) |> option.to_result(Nil)
                  }),
                )
              let Kept(lines: stored, written:, ..) =
                append(before, key, chained, stamp, backend.recorded_at(record))
              let recorded =
                list.fold(
                  settled,
                  dict.insert(before.recorded, record.id, record),
                  fn(recorded, one) {
                    case dict.get(recorded, one.owing.id) {
                      Ok(backend.Decided(outcome: backend.WasOwed, ..) as found) ->
                        dict.insert(
                          recorded,
                          one.owing.id,
                          backend.Decided(
                            ..found,
                            outcome: backend.WasApplied(one.answer),
                          ),
                        )
                      _ -> recorded
                    }
                  },
                )
              let owed =
                list.filter(before.owed, fn(owing) {
                  !list.any(settled, fn(one) { one.owing.id == owing.id })
                })
                |> list.append(option.values([owes]))
              let #(timers_after, schedules) =
                list.fold(
                  timers,
                  #(before.timers, state.schedules),
                  fn(acc, change) {
                    change_timer(acc.0, acc.1, key, change, fn(due) {
                      backend.arming_chain(key.0, key.1, record, due)
                    })
                  },
                )
              let after =
                Kept(
                  recorded:,
                  lines: stored,
                  written:,
                  turns: before.turns + 1,
                  timers: timers_after,
                  value: option.or(held.staged, before.value),
                  owed:,
                )
              let calls =
                list.fold(stored, state.calls, fn(calls, line) {
                  case line.message, line.tx == stamp {
                    backend.Call(..), True ->
                      dict.insert(
                        calls,
                        #(key.0, key.1, line.id.seq),
                        Calling(
                          at: backend.recorded_at(record),
                          state: Pending(Free),
                        ),
                      )
                    _, _ -> calls
                  }
                })
              State(
                ..state,
                kept: dict.insert(state.kept, key, after),
                stamp:,
                schedules:,
                calls:,
              )
              |> pass(key.0, passing)
              |> done(storing)
              |> drop_tracks(key, before.timers, timers)
            }
          }
          let state = case fired {
            Some(work) -> forget_track(state, work)
            None -> state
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
    // Past every line committed, before every line to come.
    Frontier(reply) -> {
      process.send(reply, Mark(tx: state.stamp + 1, partition: "", seq: 0))
      actor.continue(state)
    }
    Starts(reader, edges, reply) -> {
      let kept =
        list.fold(edges, state.edges, fn(kept, edge) {
          let #(source, kind, start) = edge
          case dict.has_key(kept, #(reader, source, kind)) {
            True -> kept
            False -> dict.insert(kept, #(reader, source, kind), start)
          }
        })
      dict.to_list(kept)
      |> list.filter_map(fn(one) {
        let #(#(r, source, kind), start) = one
        case r == reader {
          True -> Ok(#(source, kind, start))
          False -> Error(Nil)
        }
      })
      |> process.send(reply, _)
      actor.continue(State(..state, edges: kept))
    }
    Opened(key, id, reply) -> {
      let kept = kept(state, key)
      process.send(reply, #(
        dict.get(kept.recorded, id) |> option.from_result,
        dict.values(kept.timers)
          |> list.sort(fn(a, b) { string.compare(a.signal, b.signal) }),
      ))
      actor.continue(state)
    }
    SurveyOf(reader, sources, at_most, claim, reply) -> {
      let marks =
        list.filter_map(sources, fn(source) {
          dict.get(state.marks, #(reader, source))
          |> result.map(fn(mark) { #(source, mark) })
        })
      let places =
        list.flat_map(sources, fn(source) {
          candidates(state, reader, source, claim, fn(_) { True })
          |> list.take(at_most)
        })
      let timers =
        armed_of(state, reader)
        |> list.filter(fn(one) {
          timestamp.compare({ one.1 }.due, claim.now) != order.Gt
          && backend.offered(one.2, claim)
        })
        |> list.sort(fn(a, b) {
          timestamp.compare({ a.1 }.due, { b.1 }.due)
          |> order.break_tie(string.compare(
            contract.partition_text({ a.0 }.partition),
            contract.partition_text({ b.0 }.partition),
          ))
          |> order.break_tie(string.compare({ a.0 }.signal, { b.0 }.signal))
        })
        |> list.take(at_most)
        |> list.map(fn(one) { backend.Ready(Fire(one.0), { one.1 }.due) })
      let calls =
        calls_of(state, reader)
        |> list.filter(fn(one) { backend.call_offered({ one.1 }.state, claim) })
        |> list.sort(fn(a, b) {
          timestamp.compare({ a.1 }.at, { b.1 }.at)
          |> order.break_tie(string.compare(
            contract.partition_text({ a.0 }.partition),
            contract.partition_text({ b.0 }.partition),
          ))
          |> order.break_tie(int.compare({ a.0 }.seq, { b.0 }.seq))
        })
        |> list.take(at_most)
        |> list.map(fn(one) { backend.Ready(work.Call(one.0), { one.1 }.at) })
      let offers =
        list.flatten([list.map(places, backend.Behind), timers, calls])
      process.send(reply, backend.Survey(marks:, offers:))
      actor.continue(state)
    }
    WatchedOf(reader, reply) -> {
      let places =
        dict.to_list(state.places)
        |> list.filter(fn(one) { one.0.0 == reader })
      let behind =
        list.filter(places, fn(one) { behind(one.1) })
        |> list.map(fn(one) {
          #(
            one.0.1,
            { one.1 }.upto - { one.1 }.next + 1,
            { one.1 }.behind_since,
          )
        })
        // A call not done is behind in its own state machine.
        |> list.append(
          calls_of(state, reader)
          |> list.map(fn(one) { #(reader, 1, Some({ one.1 }.at)) }),
        )
        |> list.group(fn(one) { one.0 })
        |> dict.to_list
        |> list.map(fn(group) {
          let #(source, places) = group
          #(
            source,
            list.fold(places, 0, fn(sum, one) { sum + one.1 }),
            list.filter_map(places, fn(one) { option.to_result(one.2, Nil) })
              |> list.sort(timestamp.compare)
              |> list.first
              |> option.from_result,
          )
        })
      let schedules =
        list.flatten([
          list.map(places, fn(one) { { one.1 }.schedule }),
          armed_of(state, reader) |> list.map(fn(one) { one.2 }),
          calls_of(state, reader)
            |> list.map(fn(one) {
              case { one.1 }.state {
                Pending(schedule) | Begun(schedule:, ..) -> schedule
              }
            }),
        ])
      backend.Watched(
        behind:,
        marks: dict.to_list(state.marks)
          |> list.filter_map(fn(one) {
            let #(#(r, source), mark) = one
            case r == reader {
              True -> Ok(#(source, mark))
              False -> Error(Nil)
            }
          }),
        retrying: list.count(schedules, fn(schedule) {
          case schedule {
            Paused(..) -> True
            _ -> False
          }
        }),
        parked: list.count(schedules, fn(schedule) { schedule == Parked }),
        sizes: sizes(state, reader),
        // A walk here reads every line once it is committed.
        held_back: None,
      )
      |> process.send(reply, _)
      actor.continue(state)
    }
    FirstAfter(source, marks, reply) -> {
      let lines =
        partitions_of(state, source, None)
        |> list.flat_map(fn(one) { one.1.lines })
        |> list.sort(fn(a, b) {
          backend.compare_marks(backend.mark_of(a), backend.mark_of(b))
        })
      list.map(marks, fn(mark) {
        list.find(lines, fn(line) { backend.past(backend.mark_of(line), mark) })
        |> result.map(fn(line) { line.at })
        |> option.from_result
      })
      |> process.send(reply, _)
      actor.continue(state)
    }
    Walk(source, readings, limit, reply) -> {
      let lines =
        partitions_of(state, source, None)
        |> list.flat_map(fn(one) { one.1.lines })
        |> list.sort(fn(a, b) {
          backend.compare_marks(backend.mark_of(a), backend.mark_of(b))
        })
      list.map(readings, fn(one) {
        let #(reading, mark) = one
        let walked =
          list.filter(lines, fn(line) {
            backend.past(backend.mark_of(line), mark)
          })
        let more = list.length(walked) >= limit
        let walked = list.take(walked, limit)
        let mark = case list.last(walked) {
          Ok(line) -> backend.mark_of(line)
          Error(Nil) -> mark
        }
        Walked(
          reading:,
          lines: list.filter_map(walked, fn(line) {
            case backend.reads(reading, line) {
              True -> Ok(line)
              False -> Error(Nil)
            }
          }),
          mark:,
          more:,
        )
      })
      |> process.send(reply, _)
      actor.continue(state)
    }
    Note(reader, walked, claim, reply) -> {
      let #(state, noted) =
        list.fold(walked, #(state, []), fn(acc, one) {
          let #(state, noted) = acc
          let source = one.reading.source
          // A mark is a hint: it only moves forward.
          let moved = dict.insert(state.marks, #(reader, source), one.mark)
          let marks = case dict.get(state.marks, #(reader, source)) {
            Ok(mark) ->
              case backend.compare_marks(one.mark, mark) {
                order.Gt -> moved
                _ -> state.marks
              }
            Error(Nil) -> moved
          }
          let state = State(..state, marks:)
          let state =
            list.fold(one.lines, state, fn(state, line) {
              note(state, reader, line.id, line.at)
            })
          let partitions =
            list.map(one.lines, fn(line) { line.id.partition })
            |> set.from_list
          #(
            state,
            list.append(
              noted,
              candidates(state, reader, source, claim, set.contains(
                partitions,
                _,
              )),
            ),
          )
        })
      process.send(reply, noted)
      actor.continue(state)
    }
    HeadsOf(source, places, reply) -> {
      list.filter_map(places, fn(one) {
        let #(reading, place) = one
        list.reverse(kept(state, #(source, place.partition)).lines)
        |> list.find(fn(line) {
          line.id.seq >= place.next && backend.reads(reading, line)
        })
        |> result.map(fn(line) { #(reading.reader, line.id) })
      })
      |> process.send(reply, _)
      actor.continue(state)
    }
    ClaimFor(reader, works, claim, reply) -> {
      let #(state, claimed) =
        list.fold(works, #(state, []), fn(acc, work) {
          let #(state, claimed) = acc
          case claim_one(state, reader, work, claim) {
            Ok(state) -> #(state, [work, ..claimed])
            Error(Nil) -> acc
          }
        })
      process.send(reply, list.reverse(claimed))
      actor.continue(state)
    }
    Advance(reader, line, reply) -> {
      let key = #(reader, line.of, line.partition)
      case dict.get(state.places, key) {
        Ok(Place(head: Some(head), ..)) if head == line.seq -> {
          process.send(reply, True)
          actor.continue(pass(state, reader, Some(line)))
        }
        _ -> {
          process.send(reply, False)
          actor.continue(state)
        }
      }
    }
    Offered(reader, line, at, reply) -> {
      process.send(reply, is_offered(state, reader, line, at))
      actor.continue(state)
    }
    Release(reader, holder, reply) -> {
      let let_go = fn(schedule: Schedule) {
        case schedule {
          backend.Held(holder: held, ..) if held == holder -> Free
          _ -> schedule
        }
      }
      let places =
        dict.map_values(state.places, fn(key, place) {
          case key.0 == reader {
            True -> Place(..place, schedule: let_go(place.schedule))
            False -> place
          }
        })
      let schedules =
        dict.map_values(state.schedules, fn(key, schedule) {
          case key.0 == reader {
            True -> let_go(schedule)
            False -> schedule
          }
        })
      let calls =
        dict.map_values(state.calls, fn(key, row) {
          case key.0 == reader {
            True ->
              Calling(..row, state: backend.rescheduled(row.state, let_go))
            False -> row
          }
        })
      process.send(reply, Nil)
      actor.continue(State(..state, places:, schedules:, calls:))
    }
    BeginCall(reader, line, claim, reply) -> {
      let key = #(line.of, line.partition, line.seq)
      case dict.get(state.calls, key) {
        Ok(row) if line.of == reader ->
          case row.state, backend.call_offered(row.state, claim) {
            Pending(_), True -> {
              process.send(reply, backend.Began)
              let row = Calling(..row, state: Begun(claim.until, Free))
              actor.continue(
                State(..state, calls: dict.insert(state.calls, key, row)),
              )
            }
            Begun(..), True -> {
              process.send(reply, backend.Lapsed)
              actor.continue(state)
            }
            _, _ -> {
              process.send(reply, backend.NotBegun)
              actor.continue(state)
            }
          }
        _ -> {
          process.send(reply, backend.NotBegun)
          actor.continue(state)
        }
      }
    }
    PlacesOf(reader, source, reply) -> {
      dict.to_list(state.places)
      |> list.filter_map(fn(one) {
        let #(#(r, s, partition), place) = one
        case r == reader && s == source {
          True -> Ok(#(partition, place.next))
          False -> Error(Nil)
        }
      })
      |> list.sort(fn(a, b) {
        string.compare(
          contract.partition_text(a.0),
          contract.partition_text(b.0),
        )
      })
      |> process.send(reply, _)
      actor.continue(state)
    }
    LineOf(id, reply) -> {
      kept(state, #(id.of, id.partition)).lines
      |> list.find(fn(line) { line.id == id })
      |> option.from_result
      |> process.send(reply, _)
      actor.continue(state)
    }
    NextWake(state_machines, claim, reply) -> {
      let timers =
        list.flat_map(state_machines, fn(state_machine) {
          armed_of(state, state_machine)
          |> list.flat_map(fn(one) {
            let #(_, timer, schedule) = one
            case schedule {
              Parked -> []
              _ -> [timer.due, ..backend.wakes(schedule, claim)]
            }
          })
        })
      let places =
        dict.to_list(state.places)
        |> list.flat_map(fn(one) {
          let #(#(reader, _, _), place) = one
          case list.contains(state_machines, reader) {
            True -> backend.wakes(place.schedule, claim)
            False -> []
          }
        })
      let calls =
        list.flat_map(state_machines, fn(state_machine) {
          calls_of(state, state_machine)
          |> list.flat_map(fn(one) {
            backend.call_wakes({ one.1 }.state, claim)
          })
        })
      list.flatten([timers, places, calls])
      |> list.filter(fn(at) { timestamp.compare(at, claim.now) == order.Gt })
      |> list.sort(timestamp.compare)
      |> list.first
      |> option.from_result
      |> process.send(reply, _)
      actor.continue(state)
    }
    TrackOf(work, reply) -> {
      process.send(reply, track_of(state, work))
      actor.continue(state)
    }
    KeepTrack(work, track, reply) -> {
      process.send(reply, Nil)
      // Work that no longer waits at its place (passed over, delivered,
      // fired) keeps the track it has.
      actor.continue(case waiting(state, work, backend.scheduled(track)) {
        Ok(state) -> record_track(state, work, track)
        Error(Nil) -> state
      })
    }
    // Only while the work waits, parked, where it was parked.
    Unpark(work, track, reply) ->
      case set_aside_waiting(state, work) {
        False -> {
          process.send(reply, False)
          actor.continue(state)
        }
        True -> {
          process.send(reply, True)
          let assert Ok(state) = waiting(state, work, backend.scheduled(track))
          actor.continue(record_track(state, work, track))
        }
      }
    // One message to the one process: all or nothing, and only while the
    // work waits, parked, where it was parked.
    PassOver(work, track, owed, reply) -> {
      use <- bool.lazy_guard(!set_aside_waiting(state, work), fn() {
        process.send(reply, False)
        actor.continue(state)
      })
      process.send(reply, True)
      let state = case work {
        Deliver(reader, line) -> move_place(state, reader, line)
        Fire(timer) -> spend_timer(state, timer)
        work.Call(call) -> done(state, Some(call))
      }
      let owing = case work {
        Deliver(reader, _) -> Some(reader)
        work.Call(call) -> Some(call.of)
        Fire(_) -> None
      }
      let state = case owing, owed {
        Some(reader), Some(backend.Owed(partition:, line:, chain:, at:)) -> {
          let key = #(reader, partition)
          let stamp = state.stamp + 1
          let after = append(kept(state, key), key, [#(line, chain)], stamp, at)
          State(..state, kept: dict.insert(state.kept, key, after), stamp:)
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
        lines_of(one.1)
        |> list.filter(fn(line) { backend.unread_by(readers, line.message) })
      })
      |> process.send(reply, _)
      actor.continue(state)
    }
    ContentsOf(state_machine, partition, reply) -> {
      partitions_of(state, state_machine, partition)
      |> list.map(fn(one) {
        let #(partition, kept) = one
        backend.Contents(
          partition:,
          lines: lines_of(kept),
          timers: dict.values(kept.timers)
            |> list.sort(fn(a, b) { string.compare(a.signal, b.signal) }),
          calls: dict.to_list(state.calls)
            |> list.filter_map(fn(one) {
              let #(#(of, p, seq), row) = one
              case of == state_machine && p == partition {
                True -> Ok(backend.CallRow(seq:, state: row.state))
                False -> Error(Nil)
              }
            })
            |> list.sort(fn(a, b) { int.compare(a.seq, b.seq) }),
        )
      })
      |> process.send(reply, _)
      actor.continue(state)
    }
    OwedOf(state_machine, reply) -> {
      partitions_of(state, state_machine, None)
      |> list.flat_map(fn(one) {
        list.map({ one.1 }.owed, fn(owing) { #(one.0, owing) })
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

/// How many rows `state_machine` holds in each of the library's tables,
/// counted exactly.
fn sizes(state: State, state_machine: Name) -> List(#(String, Int)) {
  let partitions = partitions_of(state, state_machine, None)
  let in_kept = fn(count: fn(Kept) -> Int) {
    list.fold(partitions, 0, fn(sum, one) { sum + count(one.1) })
  }
  let ours = fn(keys: List(a), of: fn(a) -> Name) {
    list.count(keys, fn(key) { of(key) == state_machine })
  }
  [
    #("partitions", list.length(partitions)),
    #("records", in_kept(fn(kept) { dict.size(kept.recorded) })),
    #("outbox", in_kept(fn(kept) { list.length(kept.lines) })),
    #("timers", in_kept(fn(kept) { dict.size(kept.timers) })),
    #("places", ours(dict.keys(state.places), fn(key) { key.0 })),
    #("calls", ours(dict.keys(state.calls), fn(key) { key.0 })),
    #("owed", in_kept(fn(kept) { list.length(kept.owed) })),
    #("marks", ours(dict.keys(state.marks), fn(key) { key.0 })),
    #("edges", ours(dict.keys(state.edges), fn(key) { key.0 })),
    #(
      "tracks",
      ours(dict.keys(state.tracks), fn(work) {
        case work {
          Deliver(reader, _) -> reader
          work.Call(call) -> call.of
          Fire(timer) -> timer.of
        }
      }),
    ),
    #(
      "documents",
      in_kept(fn(kept) {
        case kept.value {
          Some(_) -> 1
          None -> 0
        }
      }),
    ),
  ]
}

/// A partition's lines, in order.
fn lines_of(kept: Kept) -> List(Stored) {
  list.reverse(kept.lines)
}

fn behind(place: Place) -> Bool {
  place.next <= place.upto
}

/// Note a line a reader reads on its place.
fn note(state: State, reader: Name, line: LineId, at: Timestamp) -> State {
  let places =
    dict.upsert(state.places, #(reader, line.of, line.partition), fn(place) {
      case place {
        None ->
          Place(
            next: 1,
            upto: line.seq,
            head: None,
            schedule: Free,
            behind_since: Some(at),
          )
        Some(place) ->
          Place(
            ..place,
            upto: int.max(place.upto, line.seq),
            behind_since: case behind(place) {
              True -> place.behind_since
              False -> Some(at)
            },
          )
      }
    })
  State(..state, places:)
}

/// The places of `reader` in `source` that are behind and offered, of the
/// partitions `only` keeps, those behind the longest first.
fn candidates(
  state: State,
  reader: Name,
  source: Name,
  claim: Claim,
  only: fn(Partition) -> Bool,
) -> List(Candidate) {
  dict.to_list(state.places)
  |> list.filter_map(fn(one) {
    let #(#(r, s, partition), place) = one
    case
      r == reader
      && s == source
      && behind(place)
      && only(partition)
      && backend.offered(place.schedule, claim),
      place.behind_since
    {
      True, Some(since) ->
        Ok(Candidate(
          source:,
          partition:,
          next: place.next,
          upto: place.upto,
          since:,
        ))
      _, _ -> Error(Nil)
    }
  })
  |> list.sort(fn(a, b) {
    timestamp.compare(a.since, b.since)
    |> order.break_tie(string.compare(
      contract.partition_text(a.partition),
      contract.partition_text(b.partition),
    ))
  })
}

/// Whether a line is ready at its reader's place at `at`, or, of a call,
/// at its row.
fn is_offered(state: State, reader: Name, line: LineId, at: Timestamp) -> Bool {
  case dict.get(state.calls, #(line.of, line.partition, line.seq)) {
    Ok(row) if line.of == reader ->
      case row.state {
        Pending(schedule) | Begun(schedule:, ..) -> backend.ready(schedule, at)
      }
    _ -> is_place_offered(state, reader, line, at)
  }
}

fn is_place_offered(
  state: State,
  reader: Name,
  line: LineId,
  at: Timestamp,
) -> Bool {
  case dict.get(state.places, #(reader, line.of, line.partition)) {
    Ok(Place(head: Some(head), schedule:, ..)) if head == line.seq ->
      backend.ready(schedule, at)
    _ -> False
  }
}

/// Whether a firing's guard holds: the instance is the armed one, due at
/// `at`, and offered.
fn is_firing(state: State, timer: TimerId, at: Timestamp) -> Bool {
  case
    dict.get(kept(state, #(timer.of, timer.partition)).timers, timer.signal)
  {
    Ok(row) if row.status == Armed && row.generation == timer.generation -> {
      let schedule =
        dict.get(state.schedules, #(timer.of, timer.partition, timer.signal))
        |> result.unwrap(Free)
      timestamp.compare(row.due, at) != order.Gt && backend.ready(schedule, at)
    }
    _ -> False
  }
}

fn guarded(state: State, key: Key, guard: Guard) -> Bool {
  case guard {
    backend.Unguarded -> True
    backend.Delivering(line:, now:) | backend.Hearing(line:, now:) ->
      is_offered(state, key.0, line, now)
    backend.Firing(timer:, now:) -> is_firing(state, timer, now)
    backend.Storing(call) ->
      call.of == key.0
      && call.partition == key.1
      && dict.has_key(state.calls, #(call.of, call.partition, call.seq))
  }
}

/// The armed timers of a state machine, with how each is scheduled.
fn armed_of(
  state: State,
  state_machine: Name,
) -> List(#(TimerId, Timer, Schedule)) {
  partitions_of(state, state_machine, None)
  |> list.flat_map(fn(one) {
    let #(partition, kept) = one
    dict.values(kept.timers)
    |> list.filter(fn(timer) { timer.status == Armed })
    |> list.map(fn(timer) {
      #(
        TimerId(state_machine, partition, timer.signal, timer.generation),
        timer,
        dict.get(state.schedules, #(state_machine, partition, timer.signal))
          |> result.unwrap(Free),
      )
    })
  })
}

/// Move a reader's place past the line a turn delivered, if any: the
/// delivery passed, so its open track goes.
fn pass(state: State, reader: Name, passing: Option(LineId)) -> State {
  case passing {
    None -> state
    Some(line) ->
      move_place(state, reader, line)
      |> forget_track(Deliver(reader, line))
  }
}

/// The open track of `work`, which passed, deleted: nothing reads it
/// again. A track a person parked or skipped stays.
fn forget_track(state: State, work: Work) -> State {
  case dict.get(state.tracks, work) {
    Ok(#(_, Track(status: Open, ..))) ->
      State(..state, tracks: dict.delete(state.tracks, work))
    _ -> state
  }
}

/// The tracks of the instances that a turn's timer changes disarm or
/// replace, deleted: their firings can never run, so nothing tries them
/// again and a person can do nothing with them. A track a person skipped
/// stays.
fn drop_tracks(
  state: State,
  key: Key,
  timers: Dict(String, Timer),
  changes: List(TimerChange),
) -> State {
  list.fold(changes, state, fn(state, change) {
    let signal = case change {
      backend.Arm(signal:, ..) | backend.Disarm(signal:) -> Ok(signal)
      backend.Spend(..) -> Error(Nil)
    }
    case result.try(signal, dict.get(timers, _)) {
      Error(Nil) -> state
      Ok(timer) -> {
        let work = Fire(TimerId(key.0, key.1, timer.signal, timer.generation))
        case dict.get(state.tracks, work) {
          Ok(#(_, Track(status: work.Skipped(..), ..))) | Error(Nil) -> state
          Ok(_) -> State(..state, tracks: dict.delete(state.tracks, work))
        }
      }
    }
  })
}

fn move_place(state: State, reader: Name, line: LineId) -> State {
  let key = #(reader, line.of, line.partition)
  let places =
    dict.upsert(state.places, key, fn(place) {
      case place {
        None ->
          Place(
            next: line.seq + 1,
            upto: 0,
            head: None,
            schedule: Free,
            behind_since: None,
          )
        Some(place) if place.next > line.seq -> place
        Some(place) -> {
          let place =
            Place(..place, next: line.seq + 1, head: None, schedule: Free)
          case behind(place) {
            True -> place
            False -> Place(..place, behind_since: None)
          }
        }
      }
    })
  State(..state, places:)
}

/// Whether `work` is parked and still waits at its place: its line the
/// place's head, its timer's instance armed, or its call's row there.
fn set_aside_waiting(state: State, work: Work) -> Bool {
  case track_of(state, work) {
    Some(Track(status: work.Parked(..), ..)) ->
      result.is_ok(waiting(state, work, Free))
    _ -> False
  }
}

/// The state with the schedule of `work` set to `schedule`, if the work
/// still waits at its place: its reader's place is at its line, its timer
/// is armed as that instance, or its call has its row.
fn waiting(state: State, work: Work, schedule: Schedule) -> Result(State, Nil) {
  let on_place = fn(reader: Name, line: LineId) {
    let key = #(reader, line.of, line.partition)
    case dict.get(state.places, key) {
      Ok(Place(head: Some(head), ..) as place) if head == line.seq ->
        Ok(
          State(
            ..state,
            places: dict.insert(state.places, key, Place(..place, schedule:)),
          ),
        )
      _ -> Error(Nil)
    }
  }
  case work {
    Deliver(reader, line) -> on_place(reader, line)
    work.Call(call) -> {
      let key = #(call.of, call.partition, call.seq)
      case dict.get(state.calls, key) {
        // A call begun stays begun: what is recorded of its tries does not
        // offer it to anyone before its patience lapses.
        Ok(row) -> {
          let row =
            Calling(
              ..row,
              state: backend.rescheduled(row.state, fn(_) { schedule }),
            )
          Ok(State(..state, calls: dict.insert(state.calls, key, row)))
        }
        _ -> Error(Nil)
      }
    }
    Fire(timer) ->
      case
        dict.get(kept(state, #(timer.of, timer.partition)).timers, timer.signal)
      {
        Ok(row) if row.status == Armed && row.generation == timer.generation ->
          Ok(
            State(
              ..state,
              schedules: dict.insert(
                state.schedules,
                #(timer.of, timer.partition, timer.signal),
                schedule,
              ),
            ),
          )
        _ -> Error(Nil)
      }
  }
}

/// The call stored, or passed over: its row deleted, so it is offered to
/// no one again, and the open track of its tries with it.
fn done(state: State, call: Option(LineId)) -> State {
  case call {
    None -> state
    Some(call) ->
      State(
        ..state,
        calls: dict.delete(state.calls, #(call.of, call.partition, call.seq)),
      )
      |> forget_track(work.Call(call))
  }
}

/// The calls of a state machine with no result stored, with their rows.
fn calls_of(state: State, state_machine: Name) -> List(#(LineId, Calling)) {
  dict.to_list(state.calls)
  |> list.filter_map(fn(one) {
    let #(#(of, partition, seq), row) = one
    case of == state_machine {
      True -> Ok(#(LineId(of:, partition:, seq:), row))
      False -> Error(Nil)
    }
  })
}

fn spend_timer(state: State, timer: TimerId) -> State {
  let key = #(timer.of, timer.partition)
  case dict.get(state.kept, key) {
    // A partition that holds nothing has no timer to spend.
    Error(Nil) -> state
    Ok(before) -> {
      let #(timers, schedules) =
        spend(
          before.timers,
          state.schedules,
          key,
          timer.signal,
          timer.generation,
        )
      State(
        ..state,
        kept: dict.insert(state.kept, key, Kept(..before, timers:)),
        schedules:,
      )
    }
  }
}

/// The lines given, each in its chain, written after the partition's
/// last, in one commit `tx` at `at`.
fn append(
  before: Kept,
  key: Key,
  chained: List(#(Line, work.Chain)),
  tx: Int,
  at: Timestamp,
) -> Kept {
  list.fold(chained, before, fn(kept, chained) {
    let #(line, chain) = chained
    let seq = kept.written + 1
    Kept(
      ..kept,
      lines: [
        Stored(
          id: LineId(of: key.0, partition: key.1, seq:),
          cause: line.cause,
          chain:,
          message: line.message,
          tx:,
          at:,
        ),
        ..kept.lines
      ],
      written: seq,
    )
  })
}

/// The state with `work` claimed for `claim`'s holder, if it is the
/// reader's and offered (`claim`).
fn claim_one(
  state: State,
  reader: Name,
  work: Work,
  claim: Claim,
) -> Result(State, Nil) {
  case work {
    Deliver(of, line) if of == reader -> {
      let key = #(reader, line.of, line.partition)
      case dict.get(state.places, key) {
        Ok(place) if place.next <= place.upto && line.seq >= place.next ->
          case backend.offered(place.schedule, claim) {
            False -> Error(Nil)
            True -> {
              let place =
                Place(
                  ..place,
                  head: Some(line.seq),
                  schedule: backend.claimed(place.schedule, claim),
                )
              Ok(State(..state, places: dict.insert(state.places, key, place)))
            }
          }
        _ -> Error(Nil)
      }
    }
    Fire(timer) if timer.of == reader -> {
      let key = #(timer.of, timer.partition, timer.signal)
      let row =
        dict.get(kept(state, #(timer.of, timer.partition)).timers, timer.signal)
      let schedule = dict.get(state.schedules, key) |> result.unwrap(Free)
      case row {
        Ok(row) if row.status == Armed && row.generation == timer.generation ->
          case backend.offered(schedule, claim) {
            False -> Error(Nil)
            True ->
              Ok(
                State(
                  ..state,
                  schedules: dict.insert(
                    state.schedules,
                    key,
                    backend.claimed(schedule, claim),
                  ),
                ),
              )
          }
        _ -> Error(Nil)
      }
    }
    work.Call(call) if call.of == reader -> {
      let key = #(call.of, call.partition, call.seq)
      case dict.get(state.calls, key) {
        Ok(row) ->
          case backend.call_offered(row.state, claim) {
            False -> Error(Nil)
            True -> {
              let row =
                Calling(
                  ..row,
                  state: backend.rescheduled(row.state, backend.claimed(
                    _,
                    claim,
                  )),
                )
              Ok(State(..state, calls: dict.insert(state.calls, key, row)))
            }
          }
        _ -> Error(Nil)
      }
    }
    _ -> Error(Nil)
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

/// The partitions of `state_machine` that hold anything (or only `only`), in
/// the order of their keys.
fn partitions_of(
  state: State,
  state_machine: Name,
  only: Option(Partition),
) -> List(#(Partition, Kept)) {
  dict.to_list(state.kept)
  |> list.filter_map(fn(one) {
    let #(#(of, partition), kept) = one
    case of == state_machine, only {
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
  schedules: Dict(#(Name, Partition, String), Schedule),
  key: Key,
  change: TimerChange,
  chain: fn(Timestamp) -> work.Chain,
) -> #(Dict(String, Timer), Dict(#(Name, Partition, String), Schedule)) {
  case change {
    backend.Arm(signal:, due:) -> {
      let generation = case dict.get(timers, signal) {
        Ok(timer) -> timer.generation + 1
        Error(Nil) -> 1
      }
      #(
        dict.insert(
          timers,
          signal,
          Timer(signal:, due:, generation:, status: Armed, chain: chain(due)),
        ),
        // A new instance is scheduled afresh.
        dict.delete(schedules, #(key.0, key.1, signal)),
      )
    }
    backend.Disarm(signal) ->
      case dict.get(timers, signal) {
        Ok(timer) -> #(
          dict.insert(timers, signal, Timer(..timer, status: Disarmed)),
          dict.delete(schedules, #(key.0, key.1, signal)),
        )
        Error(Nil) -> #(timers, schedules)
      }
    backend.Spend(signal, generation) ->
      spend(timers, schedules, key, signal, generation)
  }
}

/// The instance `generation` of the timer of `signal` spent, if it is
/// still the armed one.
fn spend(
  timers: Dict(String, Timer),
  schedules: Dict(#(Name, Partition, String), Schedule),
  key: Key,
  signal: String,
  generation: Int,
) -> #(Dict(String, Timer), Dict(#(Name, Partition, String), Schedule)) {
  case dict.get(timers, signal) {
    Ok(timer) if timer.status == Armed && timer.generation == generation -> #(
      dict.insert(timers, signal, Timer(..timer, status: Fired)),
      dict.delete(schedules, #(key.0, key.1, signal)),
    )
    _ -> #(timers, schedules)
  }
}

/// The partition is free: the next waiter still alive whose guard holds
/// takes it; a waiter whose guard does not hold is told so.
fn release(state: State, key: Key) -> State {
  case dict.get(state.held, key) {
    Error(Nil) -> state
    Ok(held) -> {
      process.demonitor_process(held.monitor)
      grant(
        State(..state, held: dict.delete(state.held, key)),
        key,
        held.waiting,
      )
    }
  }
}

fn grant(
  state: State,
  key: Key,
  waiting: List(#(Pid, Guard, Subject(Result(Int, Nil)))),
) -> State {
  case waiting {
    [] -> State(..state, held: dict.delete(state.held, key))
    [#(holder, guard, reply), ..rest] ->
      case process.is_alive(holder), guarded(state, key, guard) {
        False, _ -> grant(state, key, rest)
        True, False -> {
          process.send(reply, Error(Nil))
          grant(state, key, rest)
        }
        True, True -> {
          // Its end, however it ends, lets the partition go.
          let monitor = process.monitor(holder)
          let tx = state.next_tx
          process.send(reply, Ok(tx))
          let held = Held(tx:, monitor:, staged: None, waiting: rest)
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

@external(erlang, "shire_ffi", "identity")
fn to_dynamic(value: a) -> Dynamic

/// Read back a state this module stored for a state machine: a state machine's
/// state has one type, so the type is the one it was stored as.
@external(erlang, "shire_ffi", "identity")
fn from_dynamic(value: Dynamic) -> a

@external(erlang, "shire_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)

@external(erlang, "shire_ffi", "new_cell")
fn new_cell(value: Int) -> Cell

@external(erlang, "shire_ffi", "cell_get")
fn cell_get(cell: Cell) -> Int

@external(erlang, "shire_ffi", "cell_set")
fn cell_set(cell: Cell, value: Int) -> Nil

@external(erlang, "shire_ffi", "memory_turn")
fn memory_turn(native: Dynamic) -> Result(MemoryTurn, Nil)

@external(erlang, "shire_ffi", "memory_backend")
fn memory_backend(native: Dynamic) -> Result(MemoryBackend, Nil)
