//// Driving a system on Postgres: a reader that is caught up costs the same
//// whatever the size of the store, and a delivery costs a known number of
//// round trips.

import gleam/int
import gleam/list
import pog
import rig
import shire.{Applied}
import shire/contract
import shire/system.{Settled}
import shire/work.{Deliver, LineId}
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

type Proxy

@external(erlang, "postgres_test_ffi", "proxy_start")
fn proxy_start(target: Int) -> #(Int, Proxy)

@external(erlang, "postgres_test_ffi", "proxy_sent")
fn proxy_sent(proxy: Proxy) -> Int

@external(erlang, "postgres_test_ffi", "monotonic_us")
fn monotonic_us() -> Int
