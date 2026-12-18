//// Driving a system on Postgres: a reader that is caught up costs the same
//// whatever the size of the store, a delivery and a watch cost a known
//// number of round trips, and what an open transaction anywhere on the
//// server holds back is watched as held back.

import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import pog
import rig
import shire.{Applied, Crashed, NotWritten}
import shire/contract
import shire/memory
import shire/system.{Settled}
import shire/work.{Deliver, Fire, LineId}
import shire_conformance/support/driving.{add, pending, started, t0}
import shire_conformance/support/origin
import shire_conformance/support/tabs
import shire_postgres as postgres

/// What a `pending` of a system whose readers are all caught up costs,
/// over a source holding `lines` lines that none of them reads besides
/// what they read: its round trips through a proxy, and the least time of
/// five, in microseconds.
fn caught_up(lines: Int) -> #(Int, Int) {
  let assert Ok(admin) = rig.database()
  let #(port, proxy) = proxy_start(rig.port())
  let pool = rig.pool_on(port, user: "shire", size: 2)
  let schemas =
    list.map(["ledger", "book", "tabs", "a"], fn(name) {
      let schema = rig.fresh_schema("caught_" <> name)
      let assert Ok(Nil) = postgres.install(admin, schema)
      #(name, schema)
    })
  let stores =
    list.map(schemas, fn(one) {
      postgres.store(contract.name(one.0), pool, one.1)
    })
  let assert Ok(backend) = postgres.backend(stores, fn() { t0() })
  let #(_, one, tabs) = started(rig.postgres(), backend)
  list.each(["t1", "t2", "t3"], add(tabs, _))
  let assert Ok(_) = system.settle(one)
  let assert Ok(tabs_schema) = list.key_find(schemas, "tabs")
  bulk(admin, postgres.schema_name(tabs_schema), lines)
  assert pending(one, 100) == []
  let before = proxy_sent(proxy)
  assert pending(one, 100) == []
  let trips = proxy_sent(proxy) - before
  let took =
    list.map([1, 2, 3, 4, 5], fn(_) {
      let began = monotonic_us()
      assert pending(one, 100) == []
      monotonic_us() - began
    })
    |> list.fold(1_000_000_000, int.min)
  #(trips, took)
}

/// `lines` facts of a kind nobody hears, straight into the outbox of tabs,
/// over a thousand partitions, as a long life of turns would leave them.
fn bulk(admin, schema: String, lines: Int) -> Nil {
  let assert Ok(_) =
    pog.query("INSERT INTO " <> schema <> ".shire_partitions
         (state_machine, partition, written)
       SELECT 'tabs', 'b' || g, 0 FROM generate_series(0, 999) g")
    |> pog.execute(admin)
  let assert Ok(_) =
    pog.query(
      "INSERT INTO "
      <> schema
      <> ".shire_outbox (state_machine, partition, seq, cause, kind, name, topic, body, at, depth, root)
       SELECT 'tabs', 'b' || (g % 1000), g / 1000 + 1, 'id:bulk', 'fact', 'tabs', 'unheard', 'x', now(), 0,
              (SELECT root FROM "
      <> schema
      <> ".shire_outbox LIMIT 1)
       FROM generate_series(0, $1 - 1) g",
    )
    |> pog.parameter(pog.int(lines))
    |> pog.timeout(60_000)
    |> pog.execute(admin)
  Nil
}

pub fn a_caught_up_reader_costs_the_same_whatever_the_store_holds_test() {
  use _ <- rig.on_postgres()
  let #(few_trips, few_took) = caught_up(0)
  let #(many_trips, many_took) = caught_up(60_000)
  assert few_trips == many_trips
  // Reading what is new costs an index probe, not a scan of what was
  // written before: no slower with sixty thousand old lines than with
  // none, but for noise.
  assert many_took < few_took * 3 + 2000
}

/// A delivery to a listener on Postgres: the line read, BEGIN, the lock
/// with its guard, the recorded check, the state loaded and saved, the
/// record written with the place moved in the same statement, COMMIT.
pub fn a_delivery_costs_eight_round_trips_test() {
  use _ <- rig.on_postgres()
  let assert Ok(admin) = rig.database()
  let #(port, proxy) = proxy_start(rig.port())
  let pool = rig.pool_on(port, user: "shire", size: 2)
  let stores =
    list.map(["ledger", "book", "tabs", "a"], fn(name) {
      let schema = rig.fresh_schema("trips_" <> name)
      let assert Ok(Nil) = postgres.install(admin, schema)
      postgres.store(contract.name(name), pool, schema)
    })
  let assert Ok(backend) = postgres.backend(stores, fn() { t0() })
  let #(_, one, tabs) = started(rig.postgres(), backend)
  add(tabs, "t1")
  let assert Ok(_) = system.settle(one)
  let assert Applied(Nil) =
    system.send(tabs, contract.id("again"), origin.a_test(), tabs.Add("t1", 2))
  let work =
    Deliver(
      contract.name("a"),
      LineId(contract.name("tabs"), contract.partition("t1"), 4),
    )
  assert list.contains(pending(one, 100), work)
  let before = proxy_sent(proxy)
  assert system.perform(one, work) == Settled
  assert proxy_sent(proxy) - before == 8
}

/// A timer's firing on Postgres costs a known number of round trips: its
/// turn reads the partition's timer rows once, in the statement that
/// reads its record, never in one of their own.
pub fn a_firing_costs_ten_round_trips_test() {
  use _ <- rig.on_postgres()
  let assert Ok(admin) = rig.database()
  let #(port, proxy) = proxy_start(rig.port())
  let pool = rig.pool_on(port, user: "shire", size: 2)
  let stores =
    list.map(["ledger", "book", "tabs", "a"], fn(name) {
      let schema = rig.fresh_schema("fire_" <> name)
      let assert Ok(Nil) = postgres.install(admin, schema)
      postgres.store(contract.name(name), pool, schema)
    })
  let clock = memory.clock(at: t0())
  let assert Ok(backend) = postgres.backend(stores, fn() { memory.now(clock) })
  let #(_, one, tabs) = started(rig.postgres(), backend)
  add(tabs, "t1")
  let assert Ok(_) = system.settle(one)
  memory.advance(clock, by: duration.hours(2))
  let assert [work] =
    list.filter(pending(one, 100), fn(work) {
      case work {
        Fire(..) -> True
        _ -> False
      }
    })
  let before = proxy_sent(proxy)
  assert system.perform(one, work) == Settled
  assert proxy_sent(proxy) - before == 10
}

/// A timer row whose own columns the backend cannot read (its chain's
/// root, written by hand): every turn of its partition needs the row, and
/// fails as a crash, so that what it holds back is counted and parked for
/// a person rather than tried for ever as a store that did not answer.
/// Other partitions are not held back.
pub fn a_row_the_backend_cannot_read_fails_its_partition_as_a_crash_test() {
  use _ <- rig.on_postgres()
  let assert Ok(admin) = rig.database()
  let schemas =
    list.map(["ledger", "book", "tabs", "a"], fn(name) {
      #(name, rig.fresh_schema("row_" <> name))
    })
  let stores =
    list.map(schemas, fn(one) {
      let assert Ok(Nil) = postgres.install(admin, one.1)
      postgres.store(contract.name(one.0), admin, one.1)
    })
  let assert Ok(backend) = postgres.backend(stores, fn() { t0() })
  let #(_, one, tabs) = started(rig.postgres(), backend)
  add(tabs, "t1")
  let assert Ok(_) = system.settle(one)
  let assert Ok(tabs_schema) = list.key_find(schemas, "tabs")
  let assert Ok(_) =
    pog.query(
      "UPDATE "
      <> postgres.schema_name(tabs_schema)
      <> ".shire_timers SET root = 'not a root'",
    )
    |> pog.execute(admin)
  assert system.send(tabs, contract.id("x"), origin.a_test(), tabs.Add("t1", 1))
    == NotWritten(Crashed(
      "a record or timer row of the partition does not read",
    ))
  assert system.send(tabs, contract.id("y"), origin.a_test(), tabs.Open("t2"))
    == Applied(Nil)
}

/// A watch reads each state machine's store twice: what it says of its
/// backlog and of the lines it holds back, and when the first line past
/// each reader's mark in it was written. Counted once its statements are
/// prepared.
pub fn a_watch_costs_two_round_trips_per_state_machine_test() {
  use _ <- rig.on_postgres()
  let assert Ok(admin) = rig.database()
  let #(port, proxy) = proxy_start(rig.port())
  let pool = rig.pool_on(port, user: "shire", size: 2)
  let stores =
    list.map(["ledger", "book", "tabs", "a"], fn(name) {
      let schema = rig.fresh_schema("watch_" <> name)
      let assert Ok(Nil) = postgres.install(admin, schema)
      postgres.store(contract.name(name), pool, schema)
    })
  let assert Ok(backend) = postgres.backend(stores, fn() { t0() })
  let #(_, one, tabs) = started(rig.postgres(), backend)
  add(tabs, "t1")
  let assert Ok(_) = system.watch(one)
  let before = proxy_sent(proxy)
  let assert Ok(_) = system.watch(one)
  assert proxy_sent(proxy) - before == 8
}

/// A transaction that has written, open in another database of the
/// server, holds back every line committed after it began: no reader is
/// given them, and the watch says so, with the oldest's age, instead of
/// saying nothing waits. Once it ends they are delivered and the watch is
/// clean. Only the system's own lines are asserted on: any other
/// transaction open meanwhile holds them back too, never less.
pub fn a_line_an_open_transaction_holds_back_is_watched_as_held_back_test() {
  use _ <- rig.on_postgres()
  let clock = memory.clock(at: t0())
  let #(_, one, tabs) =
    started(rig.postgres(), rig.postgres_backend(fn() { memory.now(clock) }))
  let #(elsewhere, close) =
    rig.closable_pool_in("postgres", rig.port(), user: "shire", size: 1)
  let release = hold_a_write_open(elsewhere)
  add(tabs, "t1")
  memory.set(clock, to: timestamp.add(t0(), duration.minutes(5)))
  let assert Ok(watch) = system.watch(one)
  assert watch.lag == []
  assert watch.held_back
    == Some(system.HeldBack(lines: 2, oldest: duration.minutes(5)))
  assert pending(one, 100) == []
  release()
  close()
  let assert Ok(_) = settled(one, 50)
  let assert Ok(watch) = system.watch(one)
  assert watch.lag == []
  assert watch.held_back == None
}

/// Settle `system` once nothing holds its lines back: what other tests
/// left open ends soon.
fn settled(system, tries: Int) {
  let assert Ok(watch) = system.watch(system)
  case watch.held_back, tries {
    Some(_), 0 -> Error(Nil)
    Some(_), _ -> {
      process.sleep(100)
      settled(system, tries - 1)
    }
    None, _ -> {
      let assert Ok(settled) = system.settle(system)
      Ok(settled)
    }
  }
}

/// Begin a transaction on `pool` that takes a transaction id, and keep it
/// open until the function returned is called, which commits it.
fn hold_a_write_open(pool: pog.Connection) -> fn() -> Nil {
  let ready = process.new_subject()
  process.spawn(fn() {
    let stop = process.new_subject()
    let assert Ok(done) =
      pog.transaction(pool, fn(connection) {
        let assert Ok(_) =
          pog.query("SELECT pg_current_xact_id()::text")
          |> pog.execute(connection)
        process.send(ready, stop)
        process.receive(stop, 60_000)
      })
    process.send(done, Nil)
  })
  let assert Ok(stop) = process.receive(ready, 5000)
  fn() {
    let done = process.new_subject()
    process.send(stop, done)
    let assert Ok(Nil) = process.receive(done, 5000)
    Nil
  }
}

type Proxy

@external(erlang, "postgres_test_ffi", "proxy_start")
fn proxy_start(target: Int) -> #(Int, Proxy)

@external(erlang, "postgres_test_ffi", "proxy_sent")
fn proxy_sent(proxy: Proxy) -> Int

@external(erlang, "postgres_test_ffi", "monotonic_us")
fn monotonic_us() -> Int
