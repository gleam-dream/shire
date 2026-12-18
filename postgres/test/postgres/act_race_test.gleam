//// A person's acts on a parked ask that race: two people skipping it at
//// once, and a skip racing a retry whose ask is then answered. Each act
//// reads the ask parked before any of them writes (a system whose reading
//// of a track waits to be let go), so each would write if acts did not
//// check, as they write, that the ask still waits. The asker hears exactly
//// one answer: the first act writes, and every act after it finds the ask
//// no longer waiting, writes nothing, and says so. And a skip of an ask
//// waits for the lock of the partition that owes its answer, taken before
//// anything else, as a turn of that partition takes it.
////
//// The same acts run on the memory backend, but for the order of the
//// locks, which only Postgres has.

import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import pog
import rig
import shire.{Applied}
import shire/backend.{type Backend, Backend, TurnCrashed}
import shire/contract
import shire/memory
import shire/storage
import shire/system.{
  type AsideError, type StateMachine, type System, NotParked, Parked, Settled,
}
import shire/work.{type Work, Deliver, LineId}
import shire_conformance/support/codecs
import shire_conformance/support/holds
import shire_conformance/support/listing
import shire_conformance/support/orders
import shire_conformance/support/origin.{type Origin}
import shire_postgres as postgres

type Plan {
  Plan(
    plan: system.Plan(Origin),
    orders: system.Handle(
      orders.State,
      orders.Command,
      orders.Timer,
      Nil,
      orders.Refusal,
    ),
    holds: system.Handle(
      holds.State,
      holds.Command,
      holds.Timer,
      holds.Answer,
      holds.Refusal,
    ),
  )
}

type World {
  World(
    plan: Plan,
    backend: Backend,
    clock: memory.Clock,
    system: System(Origin),
    orders: StateMachine(
      orders.State,
      orders.Command,
      orders.Timer,
      Nil,
      orders.Refusal,
      Origin,
    ),
    /// Where an act that read a track and waits says so, with the subject
    /// that lets it go on.
    held: Subject(Subject(Nil)),
  )
}

fn plan() -> Plan {
  let #(plan, orders) =
    system.plan(origins: origin.codec())
    |> system.add(
      orders.definition(
        storage.document(codec: codecs.term(), initial: fn(_) {
          orders.initial()
        }),
      ),
    )
  let #(plan, holds) =
    system.add(
      plan,
      holds.definition(
        storage.document(codec: codecs.term(), initial: fn(_) {
          holds.initial()
        }),
      ),
    )
  Plan(plan, orders, holds)
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

fn on(plan: Plan, backend: Backend, clock: memory.Clock) -> World {
  let options =
    system.Options(
      ..system.defaults(),
      max_attempts: 1,
      pause: duration.seconds(1),
      longest_pause: duration.seconds(8),
    )
  let assert Ok(started) = system.start_with(plan.plan, on: backend, options:)
  let assert Ok(orders) = system.get(started, plan.orders)
  World(plan, backend, clock, started, orders, process.new_subject())
}

/// Orders and holds, with a limit of 100 on the account `a`, and the
/// order `o1` asking for a hold of 30.
fn world(backend: Backend, clock: memory.Clock) -> World {
  let world = on(plan(), backend, clock)
  let assert Ok(holds) = system.get(world.system, world.plan.holds)
  assert system.send(
      holds,
      contract.id("limit"),
      origin.a_test(),
      holds.SetLimit("a", 100),
    )
    == Applied(holds.Done)
  assert system.send(
      world.orders,
      contract.id("start-o1"),
      origin.a_test(),
      orders.Start("o1", "a", 30),
    )
    == Applied(Nil)
  world
}

/// `check` on both backends.
fn both(check: fn(World) -> Nil) -> Nil {
  let clock = memory.clock(at: t0())
  check(world(memory.backend(clock), clock))
  use world, _, _ <- on_postgres()
  check(world)
}

/// `check` on Postgres, with the pool and the schema.
fn on_postgres(
  check: fn(World, pog.Connection, postgres.Schema) -> Nil,
) -> Nil {
  use pool <- rig.on_postgres()
  let clock = memory.clock(at: t0())
  let schema = rig.fresh_schema("act_race")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let orders_store = postgres.store(contract.name("orders"), pool, schema)
  let holds_store = postgres.store(holds.name(), pool, schema)
  let assert Ok(backend) =
    postgres.backend([orders_store, holds_store], fn() { memory.now(clock) })
  check(world(backend, clock), pool, schema)
}

/// The ask the order `o1` wrote, delivered to the holds.
fn ask() -> Work {
  Deliver(holds.name(), ask_line())
}

fn ask_line() -> work.LineId {
  LineId(contract.name("orders"), contract.partition("o1"), 1)
}

/// The ask parked: its turn crashes once, on a system that parks at once.
fn parked(world: World) -> Nil {
  let crashing =
    on(
      world.plan,
      Backend(..world.backend, turn: fn(name, partition, entry, work) {
        case name == holds.name() {
          True -> Error(TurnCrashed("the holds crashed"))
          False -> world.backend.turn(name, partition, entry, work)
        }
      }),
      world.clock,
    )
  let assert Parked(_) = listing.perform(crashing.system, ask())
  assert list.map(listing.parked(world.system), fn(one) { one.work }) == [ask()]
}

/// The same world's state machines, on a system whose reading of a track
/// waits, once read, until the test lets it go: an act there reads the
/// work parked, then waits before it writes.
fn reading_then_waiting(world: World) -> World {
  let inner = world.backend
  let held = world.held
  let waiting =
    Backend(..inner, track: fn(work) {
      let read = inner.track(work)
      let release = process.new_subject()
      process.send(held, release)
      let assert Ok(Nil) = process.receive(release, 10_000)
      read
    })
  World(..on(world.plan, waiting, world.clock), held:)
}

/// `act` in a process of its own, once it read the work's track and
/// waits: the subject that lets it go on, and the one its answer comes to.
fn read_and_waiting(
  world: World,
  act: fn() -> Result(Nil, AsideError),
) -> #(Subject(Nil), Subject(Result(Nil, AsideError))) {
  let done = process.new_subject()
  process.spawn(fn() { process.send(done, act()) })
  let assert Ok(release) = process.receive(world.held, 5000)
  #(release, done)
}

/// Every answer the holds wrote to the ask.
fn answers(world: World) -> List(contract.Reply(String, String)) {
  let assert Ok(contents) =
    world.backend.contents(holds.name(), Some(contract.partition("a")))
  let asked = ask_line()
  list.flat_map(contents, fn(one) { one.lines })
  |> list.filter_map(fn(line) {
    case line.message {
      backend.Answer(ask:, came:) if ask == asked -> Ok(came)
      _ -> Error(Nil)
    }
  })
}

fn order(world: World) -> orders.State {
  let _ = listing.settle(world.system)
  let assert Ok(read) = system.read(world.orders, contract.partition("o1"))
  read.state
}

fn clean(world: World) -> Nil {
  let assert Ok(report) =
    system.reconcile(world.system, duration.minutes(5), [])
  assert report.violations == []
}

/// Two people skip the parked ask at once: both read it parked. The asker
/// is told once that it was passed over, by the person whose skip wrote;
/// the other skip answers that the ask is not parked.
pub fn two_skips_of_one_parked_ask_at_once_answer_it_once_test() {
  use world <- both
  parked(world)
  let waiting = reading_then_waiting(world)
  let #(first, one) =
    read_and_waiting(waiting, fn() {
      system.skip(waiting.system, ask(), by: "ana", because: "first")
    })
  let #(second, two) =
    read_and_waiting(waiting, fn() {
      system.skip(waiting.system, ask(), by: "bia", because: "second")
    })
  process.send(first, Nil)
  process.send(second, Nil)
  let assert Ok(one) = process.receive(one, 5000)
  let assert Ok(two) = process.receive(two, 5000)
  // One answer only.
  let assert [contract.PassedOver(by:, because: _)] = answers(world)
  assert list.contains([one, two], Ok(Nil))
  assert list.contains([one, two], Error(NotParked(ask())))
  let assert [skipped] = listing.skipped(world.system)
  assert skipped.by == by
  assert listing.parked(world.system) == []
  assert order(world) == orders.PassedOver(by, skipped.because)
  clean(world)
}

/// A person skips the parked ask while another retries it, and the ask
/// retried is answered before the skip writes: the skip writes nothing
/// and answers that the ask is not parked. The asker hears the holds'
/// answer only.
pub fn a_skip_after_a_retry_answered_the_ask_writes_nothing_test() {
  use world <- both
  parked(world)
  let waiting = reading_then_waiting(world)
  let #(release, skipped) =
    read_and_waiting(waiting, fn() {
      system.skip(waiting.system, ask(), by: "ana", because: "late")
    })
  assert system.retry(world.system, ask()) == Ok(Nil)
  assert listing.perform(world.system, ask()) == Settled
  process.send(release, Nil)
  let assert Ok(skipped) = process.receive(skipped, 5000)
  let assert [contract.Answered(_)] = answers(world)
  assert skipped == Error(NotParked(ask()))
  assert listing.skipped(world.system) == []
  assert listing.parked(world.system) == []
  assert order(world) == orders.Held(30)
  clean(world)
}

/// A person retries the parked ask while another skips it, and the skip
/// writes first: the retry writes nothing and answers that the ask is not
/// parked. Nothing is offered again, and the asker hears once that it was
/// passed over.
pub fn a_retry_after_a_skip_writes_nothing_test() {
  use world <- both
  parked(world)
  let waiting = reading_then_waiting(world)
  let #(release, retried) =
    read_and_waiting(waiting, fn() { system.retry(waiting.system, ask()) })
  assert system.skip(world.system, ask(), by: "ana", because: "first")
    == Ok(Nil)
  process.send(release, Nil)
  let assert Ok(retried) = process.receive(retried, 5000)
  assert answers(world) == [contract.PassedOver("ana", "first")]
  assert retried == Error(NotParked(ask()))
  assert listing.pending(world.system) |> list.contains(ask()) == False
  let assert [skipped] = listing.skipped(world.system)
  assert skipped.by == "ana"
  assert order(world) == orders.PassedOver("ana", "first")
  clean(world)
}

/// A person skips the parked ask while a turn of the holds' partition that
/// would owe its answer holds that partition: the skip waits for the turn
/// to end before it writes, as a turn of the partition takes its lock
/// first, and then writes the answer once.
pub fn a_skip_of_an_ask_waits_for_a_turn_of_the_partition_that_answers_test() {
  use world <- both
  parked(world)
  let holding = process.new_subject()
  let turned = process.new_subject()
  process.spawn(fn() {
    process.send(
      turned,
      world.backend.turn(
        holds.name(),
        contract.partition("a"),
        backend.Entry(contract.id("holding"), backend.Unguarded),
        fn(_) {
          let release = process.new_subject()
          process.send(holding, release)
          let _ = process.receive(release, 10_000)
          #(backend.Rollback, dynamic.nil())
        },
      ),
    )
  })
  let assert Ok(release) = process.receive(holding, 5000)
  let skipped = process.new_subject()
  process.spawn(fn() {
    process.send(
      skipped,
      system.skip(world.system, ask(), by: "ana", because: "waits"),
    )
  })
  assert process.receive(skipped, 300) == Error(Nil)
  assert answers(world) == []
  process.send(release, Nil)
  let assert Ok(Ok(_)) = process.receive(turned, 5000)
  let assert Ok(skipped) = process.receive(skipped, 5000)
  assert skipped == Ok(Nil)
  assert answers(world) == [contract.PassedOver("ana", "waits")]
  assert order(world) == orders.PassedOver("ana", "waits")
  clean(world)
}

/// On Postgres, a skip of an ask takes the lock of the partition that owes
/// its answer before it touches the place the ask waits at, as a turn of
/// that partition does: while another session holds the partition, the
/// skip waits, and the place is free for anyone to lock.
pub fn a_skip_of_an_ask_locks_the_partition_before_the_place_test() {
  use world, pool, schema <- on_postgres()
  parked(world)
  let table = fn(name) { "\"" <> postgres.schema_name(schema) <> "\"." <> name }
  let holds = process.new_subject()
  process.spawn(fn() {
    let release = process.new_subject()
    let _ =
      pog.transaction(pool, fn(conn) {
        let assert Ok(_) =
          pog.query(
            "SELECT 1 FROM "
            <> table("shire_partitions")
            <> " WHERE state_machine = 'holds' AND partition = 'a' FOR UPDATE",
          )
          |> pog.execute(conn)
        process.send(holds, release)
        let _ = process.receive(release, 10_000)
        Ok(Nil)
      })
    process.send(holds, release)
  })
  let assert Ok(release) = process.receive(holds, 2000)
  let skipped = process.new_subject()
  process.spawn(fn() {
    process.send(
      skipped,
      system.skip(world.system, ask(), by: "ana", because: "in order"),
    )
  })
  assert waiting(pool, 1)
  // The place is not locked by the skip that waits.
  let place =
    pog.transaction(pool, fn(conn) {
      pog.query(
        "SELECT 1 FROM "
        <> table("shire_places")
        <> " WHERE state_machine = 'holds' AND source = 'orders'
  AND partition = 'o1' FOR UPDATE NOWAIT",
      )
      |> pog.execute(conn)
      |> result.map(fn(returned) { returned.count })
    })
  assert place == Ok(1)
  process.send(release, Nil)
  let assert Ok(_) = process.receive(holds, 5000)
  let assert Ok(skipped) = process.receive(skipped, 5000)
  assert skipped == Ok(Nil)
  assert answers(world) == [contract.PassedOver("ana", "in order")]
  clean(world)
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
