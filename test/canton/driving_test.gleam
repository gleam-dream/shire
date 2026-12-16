//// Driving a system: bounded takes from `pending`, fair across readers;
//// copies on one backend dividing the work by claims, and taking over the
//// work of a copy that stopped; and a reader that is caught up costing
//// the same whatever the size of the store.

import canton.{Applied}
import canton/backend.{type Backend}
import canton/contract
import canton/memory
import canton/postgres
import canton/system.{type System, Settled, Stale}
import canton/work.{type Work, Deliver, Fire, LineId}
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/set
import gleam/time/duration
import gleam/time/timestamp
import pog
import support/counter
import support/ledger
import support/listing
import support/origin.{type Origin}
import support/picky
import support/rig
import support/tabs

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

/// Tabs, the ledger they tell, a second ledger `book` they copy to, and
/// picky `a` hearing what tabs added.
fn plan(rig: rig.Rig) {
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> ledger.joins(rig.storage(rig, []))
    |> ledger.joins_as("book", rig.storage(rig, []))
    |> system.add(tabs.definition("tabs", rig.storage(rig, tabs.initial())))
  let #(plan, _) =
    system.add(
      plan,
      picky.definition(
        "a",
        tabs.added("tabs"),
        rig.storage(rig, picky.initial()),
      ),
    )
  #(plan, tabs)
}

fn started(rig: rig.Rig, backend: Backend) {
  let #(plan, tabs) = plan(rig)
  let assert Ok(one) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(one, tabs)
  #(plan, one, tabs)
}

fn add(ctx, tab: String) -> Nil {
  add_amount(ctx, tab, 1)
}

fn add_amount(ctx, tab: String, amount: Int) -> Nil {
  let send = fn(id, command) {
    assert system.send(ctx, contract.id(id), origin.a_test(), command)
      == Applied(Nil)
  }
  send("open " <> tab, tabs.Open(tab))
  send("add " <> tab, tabs.Add(tab, amount))
}

fn pending(system: System(Origin), at_most: Int) -> List(Work) {
  let assert Ok(pending) = system.pending(system, at_most:)
  pending
}

fn reader(work: Work) -> String {
  case work {
    Deliver(reader, _) -> contract.name_text(reader)
    work.Call(call) -> contract.name_text(call.of)
    Fire(timer) -> contract.name_text(timer.of)
  }
}

pub fn pending_takes_at_most_what_it_is_asked_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(_, one, tabs) = started(rig, backend)
  list.each(["t1", "t2", "t3", "t4", "t5", "t6"], add(tabs, _))
  // Six lines for the ledger and six facts for a.
  let first = pending(one, 4)
  assert list.length(first) == 4
  list.each(first, fn(work) {
    assert system.perform(one, work) == Settled
  })
  let assert Ok(performed) = system.settle(one)
  assert performed == 8
  assert pending(one, 100) == []
}

pub fn a_far_behind_reader_does_not_starve_the_others_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(_, one, tabs) = started(rig, backend)
  list.each(int.range(from: 1, to: 31, with: [], run: list.prepend), fn(i) {
    add(tabs, "t" <> int.to_string(i))
  })
  let assert Applied(Nil) =
    system.send(
      tabs,
      contract.id("copy"),
      origin.a_test(),
      tabs.Copy("t1", "book", "entry"),
    )
  // a and the ledger are thirty lines behind; the book one line. A take
  // of four offers each of them some.
  let taken = pending(one, 4)
  assert list.length(taken) == 4
  assert list.map(taken, reader) |> set.from_list
    == set.from_list(["a", "ledger", "book"])
}

pub fn two_copies_divide_the_work_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, one, tabs) = started(rig, backend)
  let assert Ok(two) = system.start(plan, on: backend)
  list.each(["t1", "t2", "t3", "t4"], add(tabs, _))
  let mine = pending(one, 3)
  let theirs = pending(two, 100)
  assert list.length(mine) == 3
  assert list.length(theirs) == 5
  // What one copy took, the other is not offered.
  assert set.intersection(set.from_list(mine), set.from_list(theirs))
    == set.new()
  // A copy is offered again what it took and did not perform.
  assert pending(one, 3) == mine
  list.each(theirs, fn(work) {
    assert system.perform(two, work) == Settled
  })
  list.each(mine, fn(work) {
    assert system.perform(one, work) == Settled
  })
  assert pending(one, 100) == []
  assert pending(two, 100) == []
}

pub fn the_work_of_a_copy_that_stopped_is_taken_over_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, one, tabs) = started(rig, backend)
  let options = system.Options(..system.defaults(), claim: duration.seconds(30))
  let assert Ok(two) = system.start_with(plan, on: backend, options:)
  add(tabs, "t1")
  // One takes the work and stops before it performs any.
  let taken = pending(one, 100)
  assert list.length(taken) == 2
  assert pending(two, 100) == []
  // Its claim lapses by the backend's clock: the other copy takes it.
  memory.advance(clock, by: duration.seconds(31))
  assert set.from_list(pending(two, 100)) == set.from_list(taken)
  list.each(taken, fn(work) {
    assert system.perform(two, work) == Settled
  })
  // What the stopped copy performs late is stale.
  list.each(taken, fn(work) {
    assert system.perform(one, work) == Stale
  })
}

pub fn a_line_that_is_not_its_readers_next_does_not_run_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(_, one, tabs) = started(rig, backend)
  add(tabs, "t1")
  let assert Applied(Nil) =
    system.send(tabs, contract.id("again"), origin.a_test(), tabs.Add("t1", 2))
  // Lines of t1: a tell and a fact per addition. a's next is line 2; line 4
  // waits behind it.
  let later =
    Deliver(
      contract.name("a"),
      LineId(contract.name("tabs"), contract.partition("t1"), 4),
    )
  assert system.perform(one, later) == Stale
  let firsts = pending(one, 100) |> list.filter(fn(w) { reader(w) == "a" })
  assert firsts
    == [
      Deliver(
        contract.name("a"),
        LineId(contract.name("tabs"), contract.partition("t1"), 2),
      ),
    ]
}

/// What a `pending` of a system whose readers are all caught up costs,
/// over a source holding `lines` lines that none of them reads besides
/// what they read: its round trips through a proxy, and the least time of
/// five, in microseconds.
fn caught_up(lines: Int) -> #(Int, Int) {
  let assert Ok(admin) = rig.database()
  let #(port, proxy) = proxy_start(rig.port())
  let pool = rig.pool_on(port, user: "canton", size: 2)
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
  let #(_, one, tabs) = started(rig.Postgres, backend)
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
    pog.query(
      "INSERT INTO " <> schema <> ".canton_partitions (partition, written)
       SELECT 'b' || g, 0 FROM generate_series(0, 999) g",
    )
    |> pog.execute(admin)
  let assert Ok(_) =
    pog.query(
      "INSERT INTO "
      <> schema
      <> ".canton_outbox (partition, seq, cause, kind, name, topic, body, at, depth, root)
       SELECT 'b' || (g % 1000), g / 1000 + 1, 'id:bulk', 'fact', 'tabs', 'unheard', 'x', now(), 0,
              (SELECT root FROM "
      <> schema
      <> ".canton_outbox LIMIT 1)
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

type Proxy

@external(erlang, "canton_test_ffi", "proxy_start")
fn proxy_start(target: Int) -> #(Int, Proxy)

@external(erlang, "canton_test_ffi", "proxy_sent")
fn proxy_sent(proxy: Proxy) -> Int

@external(erlang, "flow_ffi", "monotonic_us")
fn monotonic_us() -> Int

// What to watch.

pub fn watch_says_who_is_behind_and_what_is_tried_again_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> ledger.joins(rig.storage(rig, []))
    |> system.add(tabs.definition("tabs", rig.storage(rig, tabs.initial())))
  // The counter crashes on 13, on every try.
  let #(plan, _) =
    system.add(
      plan,
      counter.definition("counter", "tabs", rig.storage(rig, counter.initial())),
    )
  let assert Ok(one) = system.start(plan, on: rig.backend(rig, clock))
  let assert Ok(tabs) = system.get(one, tabs)
  let lag_of = fn(watch: system.Watch, reader: String) {
    list.filter(watch.lag, fn(lag) {
      lag.reader == contract.name(reader) && lag.source == contract.name("tabs")
    })
  }
  let assert Ok(quiet) = system.watch(one)
  assert quiet == system.Watch(lag: [], retrying: 0, parked: 0)
  add_amount(tabs, "t1", 13)
  add_amount(tabs, "t2", 13)
  // Before any take: nothing noted, but lines past the counter's mark.
  let assert Ok(watch) = system.watch(one)
  let assert [system.Lag(lines: 0, oldest: Some(_), ..)] =
    lag_of(watch, "counter")
  // Noted: each tab's two lines, of which the counter reads the second.
  let _ = pending(one, 100)
  let assert Ok(watch) = system.watch(one)
  let assert [system.Lag(lines: 4, oldest: Some(_), ..)] =
    lag_of(watch, "counter")
  // Performed: the counter tries both again later.
  let _ = listing.settle(one)
  let assert Ok(watch) = system.watch(one)
  assert watch.retrying == 2
  assert watch.parked == 0
  let assert [system.Lag(lines: 4, ..)] = lag_of(watch, "counter")
}

// Work a copy cannot finish.

/// Steps of five seconds, up to `steps`: at each, `stuck` acts first, then
/// `healthy` lists what it is offered. Whether `healthy` was offered every
/// piece of `work` by then.
fn offered_within(
  clock: memory.Clock,
  stuck: fn() -> Nil,
  healthy: System(Origin),
  work: List(Work),
  steps: Int,
) -> Bool {
  case steps {
    0 -> False
    _ -> {
      memory.advance(clock, duration.seconds(5))
      stuck()
      let theirs = pending(healthy, 100)
      case list.all(work, list.contains(theirs, _)) {
        True -> True
        False -> offered_within(clock, stuck, healthy, work, steps - 1)
      }
    }
  }
}

pub fn a_copy_that_lists_and_never_performs_loses_its_claims_within_a_lease_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, one, tabs) = started(rig, backend)
  let assert Ok(two) = system.start(plan, on: backend)
  list.each(["t1", "t2"], add(tabs, _))
  let mine = pending(one, 100)
  assert mine != []
  assert pending(two, 100) == []
  // One keeps listing, as an observer polling `pending` would, and never
  // performs: the other is offered its work once the claim's lease (30 s)
  // has run, however often one lists.
  let listing = fn() {
    let _ = pending(one, 100)
    Nil
  }
  assert offered_within(clock, listing, two, mine, 7)
  list.each(mine, fn(work) {
    assert system.perform(two, work) == Settled
  })
}

pub fn a_copy_whose_every_turn_fails_loses_its_claims_within_a_lease_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, two, tabs) = started(rig, backend)
  // A copy that reads, and whose every write fails: its turns, and the
  // tracks that would let its claims go.
  let down = fn() { backend.StoreDown("this copy cannot write") }
  let failing =
    backend.Backend(
      ..backend,
      turn: fn(_, _, _, _) { Error(backend.Unanswered(down().reason)) },
      keep_track: fn(_, _) { Error(down()) },
      advance: fn(_, _) { Error(down()) },
    )
  let assert Ok(one) = system.start(plan, on: failing)
  list.each(["t1", "t2"], add(tabs, _))
  let mine = pending(one, 100)
  assert mine != []
  let trying = fn() {
    list.each(pending(one, 100), fn(work) {
      let _ = system.perform(one, work)
      Nil
    })
  }
  assert offered_within(clock, trying, two, mine, 7)
  list.each(mine, fn(work) {
    assert system.perform(two, work) == Settled
  })
}

pub fn a_copy_wakes_when_its_lapsed_claims_come_back_to_it_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(_, one, tabs) = started(rig, backend)
  list.each(["t1", "t2"], add(tabs, _))
  // Claimed at t0 for the default 30 s, and let lapse.
  assert pending(one, 100) != []
  memory.advance(clock, by: duration.seconds(31))
  assert pending(one, 100) == []
  assert system.next_wake(one)
    == Ok(Some(timestamp.add(t0(), duration.seconds(60))))
}

// A store whose client crashes.

pub fn a_store_call_that_crashes_is_a_store_failure_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  // As pog does on an error it has no clause for (`einval`).
  let crashing =
    backend.Backend(
      ..backend,
      survey: fn(_, _, _, _) { panic as "no clause for einval" },
      next_wake: fn(_, _) { panic as "no clause for einval" },
    )
  let #(plan, _) = plan(rig)
  let assert Ok(one) = system.start(plan, on: crashing)
  let assert Error(system.StoreError(_)) = system.pending(one, at_most: 10)
  let assert Error(system.StoreError(_)) = system.next_wake(one)
  // Starting checks every context's tables: a crash there is a context
  // whose store does not answer.
  let assert Error(_) =
    system.start(
      plan,
      on: backend.Backend(..backend, installation: fn(_) {
        panic as "no clause for einval"
      }),
    )
}

// Round trips.

/// A delivery to a listener on Postgres: the line read, BEGIN, the lock
/// with its guard, the recorded check, the state loaded and saved, the
/// record written with the place moved in the same statement, COMMIT.
pub fn a_delivery_costs_eight_round_trips_test() {
  use _ <- rig.on_postgres()
  let assert Ok(admin) = rig.database()
  let #(port, proxy) = proxy_start(rig.port())
  let pool = rig.pool_on(port, user: "canton", size: 2)
  let stores =
    list.map(["ledger", "book", "tabs", "a"], fn(name) {
      let schema = rig.fresh_schema("trips_" <> name)
      let assert Ok(Nil) = postgres.install(admin, schema)
      postgres.store(contract.name(name), pool, schema)
    })
  let assert Ok(backend) = postgres.backend(stores, fn() { t0() })
  let #(_, one, tabs) = started(rig.Postgres, backend)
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
