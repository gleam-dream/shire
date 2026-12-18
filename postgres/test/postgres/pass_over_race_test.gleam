//// A person's skip of a parked firing against a turn of the same partition
//// that runs at the same time. The skip spends the timer's instance, if it
//// is still parked and armed, in a transaction that never takes the
//// partition's lock (no answer is owed for a firing), so a turn that holds
//// the lock may have read the timer's row as armed before the skip, and
//// commit its own changes after it. Each test holds a turn open after it
//// read the partition's timer rows (its storage's save waits to be let go),
//// performs the skip meanwhile (it answers while the turn still holds the
//// lock), lets the turn commit, and checks that the partition ends as the
//// turn and then the skip would leave it: no deadline fires twice, none is
//// lost while declared, nothing waits on a deadline spent, and the
//// reconciliation finds no violation. That holds because a parked instance
//// is never offered to its own firing, the skip only marks that instance
//// fired if it is still the armed one, and a turn's arming and disarming
//// overwrite the row whatever it holds, so what the turn decided from its
//// read is what it would decide before the skip.
////
//// The same acts run on the memory backend, whose keeper serves a skip
//// between a turn's begin and its end just as Postgres does.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import pog
import rig
import shire.{type Answer, Applied, Owed}
import shire/backend.{type Backend, type Timer}
import shire/contract.{type Codec, Codec, DecodeError}
import shire/memory
import shire/storage.{Storage}
import shire/system.{type StateMachine, type System, Parked, Settled, Stale}
import shire/work.{type Work, Fire}
import shire/workflow.{
  type Answering, type Next, AnswerAtRest, AnswerNow, Rest, Wait,
}
import shire_conformance/support/codecs
import shire_conformance/support/listing
import shire_conformance/support/origin.{type Origin}
import shire_postgres as postgres

// The workflow.

type State {
  /// How many moves the rules made, and the deadlines they declare, each
  /// a wait and its minute.
  State(moves: Int, declared: List(#(Int, Int)))
}

type Command {
  /// Wait on these deadlines, in a new state.
  Go(waits: List(#(Int, Int)), now: Bool)
  /// Declare the same deadlines again, the identical ones, in a new state.
  Again(now: Bool)
  /// Rest, in a new state.
  Finish
}

type Timeout {
  Timeout(wait: Int)
}

fn minute(n: Int) -> Timestamp {
  timestamp.add(timestamp.from_unix_seconds(1_000_000), duration.minutes(n))
}

fn timers() -> Codec(Timeout) {
  Codec(
    encode: fn(timer: Timeout) { "w" <> int.to_string(timer.wait) },
    decode: fn(text) {
      case text {
        "w" <> n ->
          int.parse(n)
          |> result.map(Timeout)
          |> result.replace_error(DecodeError("not a timer: " <> text))
        _ -> Error(DecodeError("not a timer: " <> text))
      }
    },
  )
}

fn restated(state: State) -> Next(State, Timeout) {
  case state.declared {
    [] -> Rest(state, [])
    [#(wait, at), ..rest] ->
      Wait(
        state,
        until: list.fold(
          rest,
          workflow.deadline(at: minute(at), fires: Timeout(wait)),
          fn(set, one) {
            workflow.also(set, at: minute(one.1), fires: Timeout(one.0))
          },
        ),
        effects: [],
      )
  }
}

fn answering(
  now: Bool,
  next: Next(State, Timeout),
) -> Answering(State, Timeout) {
  case now {
    True -> AnswerNow(next)
    False -> AnswerAtRest(next)
  }
}

fn decide(state: State, command: Command) -> Answering(State, Timeout) {
  case command {
    Go(waits:, now:) -> answering(now, restated(State(state.moves + 1, waits)))
    Again(now:) ->
      answering(now, restated(State(..state, moves: state.moves + 1)))
    Finish -> AnswerNow(Rest(State(state.moves + 1, []), []))
  }
}

// The gate: one cell that crashes the firing's rules, one that holds the
// next turn's save until the test lets it go.

type Cells

const crashing = 1

const holding = 2

@external(erlang, "atomics", "new")
fn atomics_new(arity: Int, options: List(Nil)) -> Cells

@external(erlang, "atomics", "get")
fn atomics_get(cells: Cells, index: Int) -> Int

@external(erlang, "atomics", "put")
fn atomics_put(cells: Cells, index: Int, value: Int) -> Dynamic

@external(erlang, "atomics", "exchange")
fn atomics_exchange(cells: Cells, index: Int, value: Int) -> Int

fn set(cells: Cells, index: Int, on: Bool) -> Nil {
  let _ =
    atomics_put(cells, index, case on {
      True -> 1
      False -> 0
    })
  Nil
}

/// Whether the cell was set, unsetting it: only one turn takes a hold.
fn take(cells: Cells, index: Int) -> Bool {
  atomics_exchange(cells, index, 0) == 1
}

// The world.

type World {
  World(
    backend: Backend,
    clock: memory.Clock,
    cells: Cells,
    /// Where a turn that holds says so, with the subject that lets it go.
    held: Subject(Subject(Nil)),
    system: System(Origin),
    run: StateMachine(State, Command, Timeout, State, Nil, Origin),
    /// The pool and the schema, on Postgres.
    store: Option(#(pog.Connection, postgres.Schema)),
  )
}

fn world(
  backend: Backend,
  clock: memory.Clock,
  store: Option(#(pog.Connection, postgres.Schema)),
) -> World {
  let cells = atomics_new(2, [])
  let held = process.new_subject()
  let inner =
    storage.document(codec: codecs.term(), initial: fn(_) { State(0, []) })
  // The save comes after the turn read its timer rows and decided their
  // changes, before anything of the turn is written.
  let storage =
    Storage(..inner, save: fn(turn, changed) {
      case take(cells, holding) {
        False -> Nil
        True -> {
          let release = process.new_subject()
          process.send(held, release)
          let assert Ok(Nil) = process.receive(release, 10_000)
          Nil
        }
      }
      inner.save(turn, changed)
    })
  let run =
    shire.state_machine(
      named: contract.name("run"),
      storage:,
      evolve: workflow.evolve,
    )
    |> shire.accepts_answering(
      contract.inbox(
        of: contract.name("run"),
        commands: codecs.term(),
        key: fn(_) { contract.partition("p") },
      )
        |> contract.answering(with: codecs.term()),
      decide: workflow.deciding(fn(state, _at, command) {
        Ok(decide(state, command))
      }),
      answer: fn(_command, state: State, _changes) { state },
    )
    |> shire.timers(
      codec: timers(),
      fire: workflow.reacting(fn(state: State, _at, _timer) {
        case atomics_get(cells, crashing) {
          1 -> panic as "the firing's rules crash, as the test says"
          _ -> Ok(Rest(State(state.moves + 1, []), []))
        }
      }),
    )
  let #(plan, handle) = system.plan(origins: origin.codec()) |> system.add(run)
  let assert Ok(started) =
    system.start_with(
      plan,
      on: backend,
      options: system.Options(
        ..system.defaults(),
        max_attempts: 1,
        longest_pause: duration.seconds(30),
      ),
    )
  let assert Ok(run) = system.get(started, handle)
  World(backend:, clock:, cells:, held:, system: started, run:, store:)
}

fn on_memory() -> World {
  let clock = memory.clock(at: minute(0))
  world(memory.backend(clock), clock, None)
}

fn on_postgres(pool: pog.Connection) -> World {
  let clock = memory.clock(at: minute(0))
  let schema = rig.fresh_schema("pass_over")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let assert Ok(store) =
    postgres.store(contract.name("run"), pool, schema)
    |> postgres.lock_budget(duration.seconds(4))
  let assert Ok(backend) = postgres.backend([store], fn() { memory.now(clock) })
  world(backend, clock, Some(#(pool, schema)))
}

/// `check` on both backends.
fn both(check: fn(World) -> Nil) -> Nil {
  check(on_memory())
  use pool <- rig.on_postgres()
  check(on_postgres(pool))
}

// Acts.

fn send(world: World, id: String, command: Command) -> Answer(State, Nil) {
  system.send(world.run, contract.id(id), origin.a_test(), command)
}

fn firings(world: World) -> List(Work) {
  listing.pending(world.system)
  |> list.filter(fn(work) {
    case work {
      Fire(_) -> True
      _ -> False
    }
  })
}

/// The firing of the deadline due at `at` crashes once and is parked.
fn parked_firing(world: World, at: Int) -> Work {
  memory.set(world.clock, to: minute(at))
  set(world.cells, crashing, True)
  let assert [work] = firings(world)
  let assert Parked(_) = system.perform(world.system, work)
  set(world.cells, crashing, False)
  assert list.map(listing.parked(world.system), fn(one) { one.work }) == [work]
  work
}

/// `act`, run in a process of its own, holding its turn after the turn read
/// its timer rows; the subject that lets it go, and the one its result
/// comes to.
fn held(world: World, act: fn() -> a) -> #(Subject(Nil), Subject(a)) {
  set(world.cells, holding, True)
  let done = process.new_subject()
  process.spawn(fn() { process.send(done, act()) })
  let assert Ok(release) = process.receive(world.held, 5000)
  #(release, done)
}

/// A person's skip of `work`, run in a process of its own, answered while
/// the turn holds the partition: it never waits for the partition's lock.
fn skipped_meanwhile(world: World, work: Work) -> Nil {
  let done = process.new_subject()
  process.spawn(fn() {
    process.send(
      done,
      system.skip(world.system, work, by: "a person", because: "crashes"),
    )
  })
  let assert Ok(skipped) = process.receive(done, 3000)
  assert skipped == Ok(Nil)
}

fn rows(world: World) -> List(Timer) {
  let assert Ok(contents) =
    world.backend.contents(contract.name("run"), Some(contract.partition("p")))
  list.flat_map(contents, fn(one) { one.timers })
}

fn row(world: World, signal: String) -> Timer {
  let assert Ok(row) = list.find(rows(world), fn(one) { one.signal == signal })
  row
}

fn armed(world: World) -> List(#(Int, Timestamp)) {
  let assert Ok(read) = system.read(world.run, contract.partition("p"))
  list.map(read.armed, fn(one) { #({ one.timer }.wait, one.due) })
}

fn owed(world: World) -> List(contract.Id) {
  let assert Ok(read) = system.read(world.run, contract.partition("p"))
  list.map(read.owed, fn(one) { one.id })
}

fn state(world: World) -> State {
  let assert Ok(read) = system.read(world.run, contract.partition("p"))
  read.state
}

fn skips(world: World) -> List(Work) {
  list.map(listing.skipped(world.system), fn(one) { one.work })
}

fn clean(world: World) -> system.Report {
  let assert Ok(report) = system.reconcile(world.system, duration.hours(24), [])
  assert report.violations == []
  report
}

// A turn that declares the deadline skipped again, at the instant its row
// holds.

/// The turn read the deadline armed and kept it as it was; the skip spent
/// it meanwhile. The deadline stays spent, as if the turn came first: it
/// never fires, nothing is armed, and nothing waits on it.
pub fn a_skip_while_a_turn_declares_the_same_deadline_again_spends_it_test() {
  use world <- both
  assert send(world, "go", Go([#(1, 5)], now: True))
    == Applied(State(1, [#(1, 5)]))
  let work = parked_firing(world, 5)
  let #(release, done) =
    held(world, fn() { send(world, "again", Again(now: True)) })
  skipped_meanwhile(world, work)
  process.send(release, Nil)
  let assert Ok(answer) = process.receive(done, 5000)
  assert answer == Applied(State(2, [#(1, 5)]))
  let spent = row(world, "w1")
  assert spent.status == backend.Fired && spent.generation == 1
  assert spent.due == minute(5)
  assert armed(world) == []
  assert skips(world) == [work]
  assert listing.parked(world.system) == []
  memory.set(world.clock, to: minute(60))
  assert firings(world) == []
  assert system.perform(world.system, work) == Stale
  assert state(world) == State(2, [#(1, 5)])
  let _ = clean(world)
  Nil
}

/// The same, its command answered at rest: the turn read the deadline
/// armed, so the command is owed; the skip then spent the last deadline,
/// which leaves the answer owed with nothing armed, exactly as the skip
/// after the turn would. The reconciliation lists it owed, no violation.
pub fn a_skip_while_an_owing_turn_declares_the_same_deadline_leaves_it_owed_test() {
  use world <- both
  assert send(world, "go", Go([#(1, 5)], now: True))
    == Applied(State(1, [#(1, 5)]))
  let work = parked_firing(world, 5)
  let #(release, done) =
    held(world, fn() { send(world, "again", Again(now: False)) })
  skipped_meanwhile(world, work)
  process.send(release, Nil)
  let assert Ok(answer) = process.receive(done, 5000)
  assert answer == Owed
  assert armed(world) == []
  assert owed(world) == [contract.id("again")]
  assert { row(world, "w1") }.status == backend.Fired
  let report = clean(world)
  assert list.map(report.owed, fn(one) { one.id }) == [contract.id("again")]
  // The skip first, and the same command after it, rests and answers.
  let world = case world.store {
    None -> on_memory()
    Some(#(pool, _)) -> on_postgres(pool)
  }
  assert send(world, "go", Go([#(1, 5)], now: True))
    == Applied(State(1, [#(1, 5)]))
  let work = parked_firing(world, 5)
  assert system.skip(world.system, work, by: "a person", because: "crashes")
    == Ok(Nil)
  assert send(world, "again", Again(now: False)) == Applied(State(2, [#(1, 5)]))
  assert owed(world) == []
  Nil
}

// A turn that moves the deadline skipped.

/// The turn read the deadline armed and arms it at another instant; the
/// skip spent the old instance before the turn wrote. The turn's arming
/// is a new instance whatever the row holds: the deadline fires at its new
/// instant, once.
pub fn a_skip_while_a_turn_moves_the_deadline_leaves_the_new_one_test() {
  use world <- both
  assert send(world, "go", Go([#(1, 5)], now: True))
    == Applied(State(1, [#(1, 5)]))
  let work = parked_firing(world, 5)
  let #(release, done) =
    held(world, fn() { send(world, "move", Go([#(1, 9)], now: True)) })
  skipped_meanwhile(world, work)
  process.send(release, Nil)
  let assert Ok(answer) = process.receive(done, 5000)
  assert answer == Applied(State(2, [#(1, 9)]))
  assert armed(world) == [#(1, minute(9))]
  assert { row(world, "w1") }.generation == 2
  assert skips(world) == [work]
  fires_once(world, at: 9, generation: 2)
}

/// At minute `at` the deadline's instance `generation` is offered, fires
/// once, and nothing is offered after it.
fn fires_once(world: World, at at: Int, generation generation: Int) -> Nil {
  memory.set(world.clock, to: minute(at - 1))
  assert firings(world) == []
  memory.set(world.clock, to: minute(at))
  let assert [Fire(timer) as firing] = firings(world)
  assert timer.generation == generation
  assert system.perform(world.system, firing) == Settled
  assert firings(world) == []
  assert armed(world) == []
  memory.set(world.clock, to: minute(at + 60))
  assert firings(world) == []
  let _ = clean(world)
  Nil
}

// A turn that rests.

/// The turn read the deadline armed and disarms it; the skip spent it
/// before the turn wrote. Nothing is armed, nothing fires.
pub fn a_skip_while_a_turn_rests_leaves_nothing_armed_test() {
  use world <- both
  assert send(world, "go", Go([#(1, 5)], now: True))
    == Applied(State(1, [#(1, 5)]))
  let work = parked_firing(world, 5)
  let #(release, done) = held(world, fn() { send(world, "finish", Finish) })
  skipped_meanwhile(world, work)
  process.send(release, Nil)
  let assert Ok(answer) = process.receive(done, 5000)
  assert answer == Applied(State(2, []))
  assert armed(world) == []
  assert { row(world, "w1") }.status == backend.Disarmed
  assert skips(world) == [work]
  memory.set(world.clock, to: minute(60))
  assert firings(world) == []
  let _ = clean(world)
  Nil
}

// The turn writes first: the skip waits for the timer row and reads it
// again.

/// On Postgres, the turn that moves the deadline wrote its new instance
/// first, and waits (on a row another session holds) before its commit;
/// the skip waits for the turn's row lock, and once the turn commits it
/// finds the instance it was asked to skip no longer armed: it writes
/// nothing and answers that the firing is not parked. The moved deadline
/// stands, and fires once; the parked instance left the parked list in the
/// turn that moved it.
pub fn a_skip_that_waits_for_a_turns_timer_row_spends_nothing_test() {
  use pool <- rig.on_postgres()
  let world = on_postgres(pool)
  let assert Some(#(_, schema)) = world.store
  let timers = "\"" <> postgres.schema_name(schema) <> "\".shire_timers"
  assert send(world, "go", Go([#(1, 5), #(2, 30)], now: True))
    == Applied(State(1, [#(1, 5), #(2, 30)]))
  let work = parked_firing(world, 5)
  // Another session holds the row of the second deadline, which the turn
  // writes after the first.
  let holds = process.new_subject()
  process.spawn(fn() {
    let release = process.new_subject()
    let _ =
      pog.transaction(pool, fn(conn) {
        let assert Ok(_) =
          pog.query(
            "SELECT 1 FROM " <> timers <> " WHERE signal = 'w2' FOR UPDATE",
          )
          |> pog.execute(conn)
        process.send(holds, release)
        let _ = process.receive(release, 10_000)
        Ok(Nil)
      })
    process.send(holds, release)
  })
  let assert Ok(release) = process.receive(holds, 2000)
  let turned = process.new_subject()
  process.spawn(fn() {
    process.send(
      turned,
      send(world, "move", Go([#(1, 9), #(2, 31)], now: True)),
    )
  })
  // The turn wrote the first deadline's row, and waits on the second's.
  assert waiting(pool, 1)
  assert { row(world, "w1") }.generation == 1
  let skip = process.new_subject()
  process.spawn(fn() {
    process.send(
      skip,
      system.skip(world.system, work, by: "a person", because: "crashes"),
    )
  })
  // The skip waits too: on the row the turn wrote.
  assert waiting(pool, 2)
  assert process.receive(skip, 200) == Error(Nil)
  process.send(release, Nil)
  let assert Ok(_) = process.receive(holds, 5000)
  let assert Ok(answer) = process.receive(turned, 5000)
  assert answer == Applied(State(2, [#(1, 9), #(2, 31)]))
  let assert Ok(skipped) = process.receive(skip, 5000)
  // The skip answers that the firing is not parked, and records nothing.
  assert skipped == Error(system.NotParked(work))
  assert skips(world) == []
  assert listing.parked(world.system) == []
  let moved = row(world, "w1")
  assert moved.status == backend.Armed && moved.generation == 2
  assert armed(world) == [#(1, minute(9)), #(2, minute(31))]
  memory.set(world.clock, to: minute(8))
  assert firings(world) == []
  memory.set(world.clock, to: minute(9))
  let assert [Fire(timer) as firing] = firings(world)
  assert timer.signal == "w1" && timer.generation == 2
  assert system.perform(world.system, firing) == Settled
  assert firings(world) == []
  let _ = clean(world)
  Nil
}

/// Whether, within two seconds, at least `count` sessions of the test
/// database wait on a lock.
fn waiting(pool: pog.Connection, count: Int) -> Bool {
  waiting_loop(pool, count, 40)
}

fn waiting_loop(pool: pog.Connection, count: Int, left: Int) -> Bool {
  let assert Ok(returned) =
    pog.query(
      "SELECT count(*)::int FROM pg_stat_activity
WHERE datname = current_database() AND wait_event_type = 'Lock'",
    )
    |> pog.returning(decode.field(0, decode.int, decode.success))
    |> pog.execute(pool)
  case returned.rows, left {
    [found], _ if found >= count -> True
    _, 0 -> False
    _, _ -> {
      process.sleep(50)
      waiting_loop(pool, count, left - 1)
    }
  }
}

// The firing itself.

/// A person's skip that found the firing parked reaches the store only
/// after another person's retry, and the firing retried runs meanwhile:
/// the firing is no longer parked, so the skip writes nothing (the backend
/// says so), and the firing commits: its rules ran, and no skip is
/// recorded.
pub fn a_skip_while_the_retried_firing_runs_test() {
  use world <- both
  assert send(world, "go", Go([#(1, 5)], now: True))
    == Applied(State(1, [#(1, 5)]))
  let work = parked_firing(world, 5)
  // The skip read the work parked, as `system.skip` does first.
  let assert Ok(Some(track)) = world.backend.track(work)
  assert system.retry(world.system, work) == Ok(Nil)
  let #(release, done) =
    held(world, fn() { listing.perform(world.system, work) })
  // The rest of the skip: what `system.skip` asks of the backend.
  assert world.backend.pass_over(
      work,
      work.Track(
        ..track,
        retry_at: None,
        status: work.Skipped(
          by: "a person",
          because: "crashes",
          at: memory.now(world.clock),
        ),
      ),
      None,
    )
    == Ok(False)
  process.send(release, Nil)
  let assert Ok(performed) = process.receive(done, 5000)
  // The firing settled: its rules ran and rested the run.
  assert performed == Settled
  assert state(world) == State(2, [])
  assert armed(world) == []
  // And no skip is recorded.
  assert skips(world) == []
  let _ = clean(world)
  Nil
}
