//// Benchmarks of the reference flow and of the Postgres backend's reads,
//// on the test database. Not a test: start the database
//// (`sh scripts/test-db.sh start`), then run
////
////     BENCH=flow gleam run -m flow_bench
////
//// with BENCH one of `flow` (the flow end to end, 1, 2 and 4 copies),
//// `hot` (one partition against the lock budget), `grow` (pending, heads
//// and due as a source grows to 10,000 and 100,000 partitions, and a
//// listener 100,000 lines behind), `fanout` (one fact to 1, 5 and 20
//// listeners), `timers` (100,000 armed timers, 1% due) or `million` (a
//// source past 1,000,000 lines). Each runs three times and reports the
//// spread; each works in schemas of its own and drops them at the end.
//// With SHARED set, `flow` keeps the flow's state machines in one schema
//// instead of one each.
//// For `flow`, ORDERS sets the orders per run (300); each copy runs a
//// `shire/driver`, taking BATCH pieces of work at a time (100) and
//// sleeping at most SLEEP milliseconds (5); COPIES runs one number of
//// copies (1, 2 and 4); RUNS sets the runs per number (3). Each run
//// closes its pools and its proxy, and says what the server's busy
//// connections were doing (sampled every 20 ms), the time per round trip
//// and the host's load. Run one at a time, and not beside the chaos
//// run, which terminates connections.

import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import pog
import rig
import shire.{Accept, Applied, Reaction}
import shire/backend
import shire/contract.{type Name}
import shire/driver
import shire/memory
import shire/storage
import shire/system.{type System}
import shire/work
import shire_conformance/flow/app
import shire_conformance/flow/state
import shire_conformance/support/codecs
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads
import shire_postgres as postgres

pub fn main() -> Nil {
  let assert Ok(_) = rig.database()
  let which = getenv("BENCH") |> result.unwrap("flow")
  case which {
    "flow" -> flow_bench()
    "hot" -> hot_bench()
    "grow" -> grow_bench()
    "fanout" -> fanout_bench()
    "timers" -> timers_bench()
    "million" -> million_bench()
    other -> io.println("no bench named " <> other)
  }
  drop_schemas()
}

// Measuring.

pub type Stats {
  Stats(n: Int, p50: Float, p99: Float, mean: Float)
}

fn stats(samples: List(Int)) -> Stats {
  let sorted = list.sort(samples, int.compare)
  let n = list.length(sorted)
  let at = fn(q: Float) {
    let i = int.min(n - 1, float.truncate(int.to_float(n) *. q))
    case list.drop(sorted, i) {
      [x, ..] -> int.to_float(x) /. 1000.0
      [] -> 0.0
    }
  }
  let sum = list.fold(sorted, 0, int.add)
  Stats(
    n,
    at(0.5),
    at(0.99),
    int.to_float(sum) /. int.to_float(int.max(n, 1)) /. 1000.0,
  )
}

fn ms(x: Float) -> String {
  float.to_string(float.to_precision(x, 2)) <> " ms"
}

fn show(stats: Stats) -> String {
  "p50 "
  <> ms(stats.p50)
  <> ", p99 "
  <> ms(stats.p99)
  <> " (n "
  <> int.to_string(stats.n)
  <> ")"
}

/// Three runs: the mean and the spread (lowest, highest) of a number.
fn spread(name: String, unit: String, runs: List(Float)) -> Nil {
  let lo = list.fold(runs, 1.0e18, float.min)
  let hi = list.fold(runs, -1.0e18, float.max)
  let mean = list.fold(runs, 0.0, float.add) /. int.to_float(list.length(runs))
  io.println(
    "  "
    <> name
    <> ": "
    <> float.to_string(float.to_precision(mean, 2))
    <> " "
    <> unit
    <> " (spread "
    <> float.to_string(float.to_precision(lo, 2))
    <> " to "
    <> float.to_string(float.to_precision(hi, 2))
    <> ")",
  )
}

fn timed(body: fn() -> a) -> #(a, Int) {
  let began = monotonic_us()
  let done = body()
  #(done, monotonic_us() - began)
}

/// The time of a driver on the bench: the runtime's timers. It measures
/// by the backends' manual clock, which `tick` moves with the wall clock.
fn bench_time(_clock: memory.Clock) -> driver.Time {
  driver.real_time()
}

/// Move the manual clock on as real time passes, every 50 ms, for ever:
/// work tried again after a pause comes due.
fn tick(clock: memory.Clock) -> Nil {
  process.sleep(50)
  memory.advance(clock, duration.milliseconds(50))
  tick(clock)
}

// 1. The flow end to end.

fn flow_bench() -> Nil {
  let orders = getenv("ORDERS") |> result.try(int.parse) |> result.unwrap(300)
  io.println(
    "flow: "
    <> int.to_string(orders)
    <> " orders, 10 customers each with a series of their own, policy approves",
  )
  let levels = case getenv("COPIES") |> result.try(int.parse) {
    Ok(copies) -> [copies]
    Error(Nil) -> [1, 2, 4]
  }
  list.each(levels, fn(copies) {
    io.println(int.to_string(copies) <> " copies, a pool of 5 each:")
    let runs =
      list.map(
        upto(getenv("RUNS") |> result.try(int.parse) |> result.unwrap(3)),
        fn(_) { flow_run(orders, copies) },
      )
    spread("orders/s", "", list.map(runs, fn(r) { r.0 }))
    spread("open p50", "ms", list.map(runs, fn(r) { r.1.p50 }))
    spread("open p99", "ms", list.map(runs, fn(r) { r.1.p99 }))
    spread("open-to-posted p50", "ms", list.map(runs, fn(r) { r.2.p50 }))
    spread("open-to-posted p99", "ms", list.map(runs, fn(r) { r.2.p99 }))
    spread("round trips per order", "", list.map(runs, fn(r) { r.3 }))
    spread("turns settled per order", "", list.map(runs, fn(r) { r.4 }))
    spread("pending calls per order", "", list.map(runs, fn(r) { r.5 }))
    spread("stale performs per order", "", list.map(runs, fn(r) { r.6 }))
    spread("server connections", "", list.map(runs, fn(r) { r.7 }))
  })
}

fn flow_run(orders: Int, copies: Int) {
  // Every pool and the proxy close at the end of the run: runs repeated
  // in one process would otherwise run out of sockets.
  let #(setup, close_setup) =
    rig.closable_pool_on(rig.port(), user: "shire", size: 2)
  let shared = case getenv("SHARED") {
    Ok(_) -> option.Some(rig.fresh_schema("bench_shared"))
    Error(Nil) -> None
  }
  let schemas =
    list.map(app.names(), fn(name) {
      let schema =
        option.lazy_unwrap(shared, fn() {
          rig.fresh_schema("bench_" <> contract.name_text(name))
        })
      let assert Ok(Nil) = postgres.install(setup, schema)
      #(name, schema)
    })
  let #(port, proxy) = proxy_start(rig.port())
  let clock = memory.clock(at: app.t0())
  let tag = "bench" <> int.to_string(state.unique())
  let #(plan, handles) = app.plan(rig.postgres(), tag, True)
  let pools =
    list.map(list.repeat(Nil, copies), fn(_) {
      rig.closable_pool_on(port, user: "shire", size: 5)
    })
  let apps =
    list.map(pools, fn(one) {
      let pool = one.0
      let stores =
        list.map(schemas, fn(one) { postgres.store(one.0, pool, one.1) })
      let assert Ok(backend) =
        postgres.backend(stores, fn() { memory.now(clock) })
      app.start(tag, rig.postgres(), clock, backend, plan, handles)
    })
  let assert [first, ..] = apps
  let customers =
    list.map(list.repeat(Nil, 10), fn(_) { Nil })
    |> list.index_map(fn(_, i) { "cu" <> int.to_string(i) })
  list.each(customers, fn(c) {
    let assert Applied(Nil) = app.set_limit(first, c, 1_000_000_000)
  })
  let before = proxy_sent(proxy)
  let drivers =
    list.map(apps, fn(copy) {
      let assert Ok(started) =
        driver.start(
          copy.system,
          driver.Options(
            ..driver.defaults(),
            batch: getenv("BATCH")
              |> result.try(int.parse)
              |> result.unwrap(100),
            // Work another copy writes wakes nobody here: look again soon,
            // as the bench's own loop did before the driver.
            longest_sleep: duration.milliseconds(
              getenv("SLEEP") |> result.try(int.parse) |> result.unwrap(5),
            ),
          ),
          bench_time(clock),
        )
      started.data
    })
  let ticker = process.spawn_unlinked(fn() { tick(clock) })
  let sampler = start_sampler(setup)
  let began = monotonic_us()
  // The feeder opens every order, as fast as one caller can.
  let opened =
    list.map(list.repeat(Nil, orders) |> list.index_map(fn(_, i) { i }), fn(i) {
      let id = "o" <> int.to_string(i)
      let customer = "cu" <> int.to_string(i % 10)
      let #(answer, took) =
        timed(fn() {
          app.open_with(first, id, customer, customer, 10 + i % 90, 60)
        })
      // An order opens owing its answer until its approval settles it.
      let assert True = answer == Applied(Nil) || answer == shire.Owed
      #(id, customer, monotonic_us(), took)
    })
  let open_stats = stats(list.map(opened, fn(o) { o.3 }))
  let at = dict.from_list(list.map(opened, fn(o) { #(o.0, o.2) }))
  let connections = server_connections(setup)
  // Watch the books: when each order is posted.
  let posted = watch(first, customers, orders, dict.new())
  let took = monotonic_us() - began
  let statuses =
    list.map(drivers, fn(one) {
      let assert Ok(status) = driver.status(one, 60_000)
      driver.stop(one, 60_000)
      status
    })
  process.kill(ticker)
  let trips = proxy_sent(proxy) - before
  say_samples(sampler, statuses, took, trips)
  list.each(pools, fn(one) { one.1() })
  proxy_stop(proxy)
  list.each(
    list.unique(list.map(schemas, fn(one) { postgres.schema_name(one.1) })),
    fn(schema) {
      let _ =
        pog.query("DROP SCHEMA " <> schema <> " CASCADE")
        |> pog.execute(setup)
      Nil
    },
  )
  close_setup()
  let latency =
    dict.to_list(posted)
    |> list.map(fn(one) {
      let assert Ok(opened_at) = dict.get(at, one.0)
      one.1 - opened_at
    })
  let total = fn(of: fn(driver.Status) -> Int) {
    list.fold(statuses, 0, fn(sum, status) { sum + of(status) })
  }
  let per = fn(x: Int) { int.to_float(x) /. int.to_float(orders) }
  #(
    int.to_float(orders) *. 1_000_000.0 /. int.to_float(took),
    open_stats,
    stats(latency),
    per(trips),
    per(total(fn(status) { status.settled })),
    per(total(fn(status) { status.rounds })),
    per(total(fn(status) { status.stale })),
    int.to_float(connections),
  )
}

/// Wait until every order is posted, polling the books: when each was
/// first seen posted.
fn watch(s: app.App, customers, orders: Int, seen) {
  case dict.size(seen) >= orders {
    True -> seen
    False -> {
      process.sleep(10)
      let now = monotonic_us()
      let seen =
        list.fold(customers, seen, fn(seen, c) {
          case reads.state(s.ledger, contract.partition(c)) {
            Ok(books) ->
              dict.fold(books.posted, seen, fn(seen, order, _) {
                case dict.has_key(seen, order) {
                  True -> seen
                  False -> dict.insert(seen, order, now)
                }
              })
            Error(_) -> seen
          }
        })
      watch(s, customers, orders, seen)
    }
  }
}

fn server_connections(pool: pog.Connection) -> Int {
  let assert Ok(returned) =
    pog.query(
      "SELECT count(*)::int FROM pg_stat_activity WHERE datname = 'shire_test'",
    )
    |> pog.returning(decode_int())
    |> pog.execute(pool)
  let assert [n] = returned.rows
  n
}

/// A process that samples, every 20 ms, what each busy server connection
/// of the test database waits on; asked, it answers the counts and stops.
fn start_sampler(
  pool: pog.Connection,
) -> process.Subject(process.Subject(dict.Dict(String, Int))) {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let asks = process.new_subject()
    process.send(ready, asks)
    sample(pool, asks, dict.new())
  })
  let assert Ok(asks) = process.receive(ready, 5000)
  asks
}

fn sample(
  pool: pog.Connection,
  asks: process.Subject(process.Subject(dict.Dict(String, Int))),
  counts: dict.Dict(String, Int),
) -> Nil {
  case process.receive(asks, 20) {
    Ok(reply) -> process.send(reply, counts)
    Error(Nil) -> {
      let one = fn(n) { option.unwrap(n, 0) + 1 }
      let counts = case
        pog.query(
          "SELECT CASE WHEN wait_event_type IN ('Lock', 'LWLock')
             THEN wait_event_type || ' ' || wait_event || ' in '
               || left(regexp_replace(query, '\\s+', ' ', 'g'), 40)
             ELSE coalesce(wait_event_type, 'on CPU') END
           FROM pg_stat_activity
           WHERE datname = 'shire_test' AND state = 'active'
             AND pid <> pg_backend_pid()",
        )
        |> pog.returning({
          use w <- decode.field(0, decode.string)
          decode.success(w)
        })
        |> pog.execute(pool)
      {
        Ok(returned) ->
          list.fold(
            returned.rows,
            dict.upsert(counts, "samples", one),
            fn(counts, wait) { dict.upsert(counts, wait, one) },
          )
        Error(_) -> counts
      }
      sample(pool, asks, counts)
    }
  }
}

/// Say what the busy server connections did, how long a round trip took,
/// what the drivers found, and the host's load.
fn say_samples(
  sampler: process.Subject(process.Subject(dict.Dict(String, Int))),
  statuses: List(driver.Status),
  took: Int,
  trips: Int,
) -> Nil {
  let counts = process.call(sampler, 5000, fn(reply) { reply })
  let samples = dict.get(counts, "samples") |> result.unwrap(1)
  let busy =
    dict.delete(counts, "samples")
    |> dict.to_list
    |> list.sort(fn(a, b) { int.compare(b.1, a.1) })
  let per_sample = fn(n: Int) {
    float.to_string(float.to_precision(
      int.to_float(n) /. int.to_float(samples),
      2,
    ))
  }
  let total = fn(of: fn(driver.Status) -> Int) {
    list.fold(statuses, 0, fn(sum, status) { sum + of(status) })
  }
  io.println(
    "    busy server connections, mean: "
    <> string.join(
      list.map(busy, fn(one) { one.0 <> " " <> per_sample(one.1) }),
      ", ",
    )
    <> "; us per round trip: "
    <> int.to_string(took / int.max(trips, 1))
    <> "; failures: "
    <> int.to_string(total(fn(s) { s.failures }))
    <> "; load: "
    <> string.trim(load()),
  )
}

@external(erlang, "postgres_test_ffi", "load")
fn load() -> String

fn decode_int() {
  use n <- decode.field(0, decode.int)
  decode.success(n)
}

// Shared: a counter state machine and a listener of its facts.

fn counter_inbox(name: Name) {
  contract.inbox(of: name, commands: codecs.term(), key: fn(c: #(String, Int)) {
    contract.partition(c.0)
  })
}

fn counted() {
  contract.topic(
    of: contract.name("src"),
    kind: "counted",
    codec: codecs.term(),
  )
}

/// A counter on `name` that, when `announces`, announces each count, and
/// when `arms` > 0, arms a timer that many seconds on.
fn source(store, announces: Bool) {
  shire.state_machine(
    named: contract.name("src"),
    storage: store(),
    evolve: fn(n, by) { n + by },
  )
  |> shire.accepts(
    counter_inbox(contract.name("src")),
    decide: fn(_, at, c: #(String, Int)) {
      Accept([1], case announces, c.1 {
        _, n if n < 0 -> [
          shire.arm(at: timestamp.add(at, duration.seconds(-n)), timer: #(
            c.0,
            0,
          )),
        ]
        True, _ -> [shire.announce(counted(), c)]
        False, _ -> []
      })
    },
  )
  |> shire.timers(codec: codecs.term(), fire: fn(_, _, _: #(String, Int)) {
    Reaction([1], [])
  })
}

fn listener(name: String, store) {
  shire.state_machine(
    named: contract.name(name),
    storage: store(),
    evolve: fn(n, by) { n + by },
  )
  |> shire.accepts(counter_inbox(contract.name(name)), decide: fn(_, _, _) {
    Accept([1], [])
  })
  |> shire.hears(
    [
      shire.on_fact(counted(), from: shire.FromBeginning, as_heard: fn(heard) {
        let c: #(String, Int) = heard.fact
        [#(contract.partition(c.0), c)]
      }),
    ],
    react: fn(_, _, _) { Reaction([1], []) },
  )
}

fn document() {
  storage.document(codec: codecs.term(), initial: fn(_) { 0 })
}

/// A system of the source and `listeners` listeners, each state machine in a
/// fresh schema: the system, the source, the backend.
fn counters(pool, listeners: Int, clock: memory.Clock) {
  let names = [
    "src",
    ..list.map(upto(listeners), fn(i) { "l" <> int.to_string(i) })
  ]
  let stores =
    list.map(names, fn(name) {
      let schema = rig.fresh_schema("bench_" <> name)
      let assert Ok(Nil) = postgres.install(pool, schema)
      postgres.store(contract.name(name), pool, schema)
    })
  let assert Ok(backend) = postgres.backend(stores, fn() { memory.now(clock) })
  let #(plan, src) =
    system.plan(origins: origin.codec()) |> system.add(source(document, True))
  let plan =
    list.fold(upto(listeners), plan, fn(plan, i) {
      system.add(plan, listener("l" <> int.to_string(i), document)).0
    })
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(src) = system.get(started, src)
  #(started, src, backend, stores)
}

fn upto(n: Int) -> List(Int) {
  int.range(from: n, to: 0, with: [], run: list.prepend)
}

/// Write `count` lines in partitions `p0`.. `p<partitions - 1>` of the
/// source, through the backend's turns, from 20 processes at once.
fn fill(backend: backend.Backend, partitions: Int, count: Int, fact: Bool) {
  let per = count / 20
  let done = process.new_subject()
  list.each(upto(20), fn(w) {
    process.spawn(fn() {
      list.each(upto(per), fn(i) {
        let n = { w - 1 } * per + i
        let key = "p" <> int.to_string(n % partitions)
        let line =
          backend.Fact(
            of: contract.name("src"),
            kind: case fact {
              True -> "counted"
              False -> "other"
            },
            body: codecs.term().encode(#(key, n)),
          )
        let id = contract.id("fill-" <> int.to_string(n))
        let assert Ok(_) =
          backend.turn(
            contract.name("src"),
            contract.partition(key),
            backend.Entry(contract.id("forged"), backend.Unguarded),
            fn(_) {
              #(
                backend.Commit(
                  record: backend.Decided(
                    id:,
                    command: "",
                    outcome: backend.WasApplied(""),
                    source: backend.Direct("a bench|it fills"),
                    at: backend.now(),
                  ),
                  lines: [backend.Line(id, line)],
                  timers: [],
                  owes: option.None,
                  settled: [],
                ),
                to_dynamic(Nil),
              )
            },
          )
        Nil
      })
      process.send(done, Nil)
    })
  })
  list.each(upto(20), fn(_) {
    let assert Ok(Nil) = process.receive(done, 3_600_000)
  })
}

// 2. A hot partition.

fn hot_bench() -> Nil {
  io.println("hot: one partition, 50 processes, 40 turns each, no retry")
  list.each([5, 50, 1000], fn(budget_ms) {
    io.println("lock budget " <> int.to_string(budget_ms) <> " ms:")
    let runs = list.map([1, 2, 3], fn(_) { hot_run(budget_ms) })
    spread("busy rate", "%", list.map(runs, fn(r) { r.0 }))
    spread("applied turns/s", "", list.map(runs, fn(r) { r.1 }))
    spread("turn p50", "ms", list.map(runs, fn(r) { r.2.p50 }))
    spread("turn p99", "ms", list.map(runs, fn(r) { r.2.p99 }))
  })
}

fn hot_run(budget_ms: Int) {
  let pool = rig.pool(user: "shire", size: 20)
  let schema = rig.fresh_schema("bench_hot")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let assert Ok(store) =
    postgres.store(contract.name("src"), pool, schema)
    |> postgres.lock_budget(duration.milliseconds(budget_ms))
  let clock = memory.clock(at: app.t0())
  let assert Ok(backend) = postgres.backend([store], fn() { memory.now(clock) })
  let #(plan, src) =
    system.plan(origins: origin.codec())
    |> system.add(source(document, False))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(src) = system.get(started, src)
  let done = process.new_subject()
  let began = monotonic_us()
  list.each(upto(50), fn(p) {
    process.spawn(fn() {
      let answers =
        list.map(upto(40), fn(i) {
          timed(fn() {
            system.send(
              src,
              contract.id(int.to_string(p) <> "-" <> int.to_string(i)),
              origin.a_test(),
              #("hot", i),
            )
          })
        })
      process.send(done, answers)
    })
  })
  let answers =
    list.flat_map(upto(50), fn(_) {
      let assert Ok(a) = process.receive(done, 600_000)
      a
    })
  let took = monotonic_us() - began
  let busy = list.count(answers, fn(a) { a.0 == shire.NotWritten(shire.Busy) })
  let applied = list.count(answers, fn(a) { a.0 == Applied(Nil) })
  #(
    int.to_float(busy) *. 100.0 /. int.to_float(list.length(answers)),
    int.to_float(applied) *. 1_000_000.0 /. int.to_float(took),
    stats(list.map(answers, fn(a) { a.1 })),
  )
}

// 3 and 4. A source growing to 10,000 and 100,000 partitions; a listener
// far behind.

fn grow_bench() -> Nil {
  let pool = rig.pool(user: "shire", size: 20)
  list.each([10_000, 100_000], fn(partitions) {
    io.println(
      "grow: "
      <> int.to_string(partitions)
      <> " partitions of one line each, one listener",
    )
    let clock = memory.clock(at: app.t0())
    let #(started, _src, backend, stores) = counters(pool, 1, clock)
    let #(_, filled) =
      timed(fn() { fill(backend, partitions, partitions, True) })
    io.println("  filled in " <> ms(int.to_float(filled) /. 1000.0))
    // Behind: every line unread.
    let #(listed, took) = timed(fn() { system.pending(started, at_most: 1000) })
    let assert Ok(listed) = listed
    io.println(
      "  pending with the listener "
      <> int.to_string(partitions)
      <> " lines behind: "
      <> int.to_string(list.length(listed))
      <> " pieces of work listed in "
      <> ms(int.to_float(took) /. 1000.0),
    )
    let behind =
      list.map([1, 2, 3], fn(_) {
        let #(_, t) = timed(fn() { system.pending(started, at_most: 100) })
        int.to_float(t) /. 1000.0
      })
    spread("take of 100, all behind", "ms", behind)
    // Catch up: perform what is listed, page by page, timed.
    let #(caught, took) = timed(fn() { catch_up(started, 0) })
    io.println(
      "  caught up "
      <> int.to_string(caught)
      <> " deliveries in "
      <> ms(int.to_float(took) /. 1000.0)
      <> ": "
      <> int.to_string(caught * 1_000_000 / int.max(took, 1))
      <> " per second, one driver",
    )
    // Caught up: what an idle pending costs at this size.
    let idle =
      list.map([1, 2, 3], fn(_) {
        let #(_, t) = timed(fn() { system.pending(started, at_most: 1000) })
        int.to_float(t) /. 1000.0
      })
    spread("pending, caught up", "ms", idle)
    let heads =
      list.map([1, 2, 3], fn(_) {
        let #(_, t) = timed(fn() { system.pending(started, at_most: 100) })
        int.to_float(t) /. 1000.0
      })
    spread("take of 100, caught up", "ms", heads)
    let due =
      list.map([1, 2, 3], fn(_) {
        let #(_, t) = timed(fn() { survey_due(backend, clock) })
        int.to_float(t) /. 1000.0
      })
    spread("due", "ms", due)
    let parked =
      list.map([1, 2, 3], fn(_) {
        let #(_, t) = timed(fn() { system.parked(started) })
        int.to_float(t) /. 1000.0
      })
    spread("parked", "ms", parked)
    let contents =
      list.map([1], fn(_) {
        let #(_, t) =
          timed(fn() { backend.contents(contract.name("src"), None) })
        int.to_float(t) /. 1000.0
      })
    spread("contents of the source (reconcile reads it)", "ms", contents)
    explain_heads(pool, stores)
  })
}

/// Perform everything pending until nothing is: how many settled.
fn catch_up(started: System(Origin), settled: Int) -> Int {
  let assert Ok(listed) = system.pending(started, at_most: 1000)
  case listed {
    [] -> settled
    works ->
      catch_up(
        started,
        list.fold(works, settled, fn(n, w) {
          case system.perform(started, w) {
            system.Settled -> n + 1
            _ -> n
          }
        }),
      )
  }
}

/// The plan of the heads query as the backend runs it, for the listener
/// over the source.
fn explain_heads(pool: pog.Connection, stores) -> Nil {
  let _ = stores
  let assert Ok(rows) =
    pog.query(
      "SELECT nspname FROM pg_namespace WHERE nspname LIKE 't%\\_bench\\_src' ORDER BY oid DESC LIMIT 1",
    )
    |> pog.returning({
      use s <- decode.field(0, decode.string)
      decode.success(s)
    })
    |> pog.execute(pool)
  let assert [src] = rows.rows
  let assert Ok(rows) =
    pog.query(
      "SELECT nspname FROM pg_namespace WHERE nspname LIKE 't%\\_bench\\_l1' ORDER BY oid DESC LIMIT 1",
    )
    |> pog.returning({
      use s <- decode.field(0, decode.string)
      decode.success(s)
    })
    |> pog.execute(pool)
  let assert [l1] = rows.rows
  io.println("  plan (src " <> src <> ", reader " <> l1 <> "):")
  list.each(string.split(heads_sql(src, l1), ";\n"), fn(sql) {
    let assert Ok(plan) =
      pog.query("EXPLAIN (ANALYZE, BUFFERS) " <> sql)
      |> pog.returning({
        use s <- decode.field(0, decode.string)
        decode.success(s)
      })
      |> pog.execute(pool)
    list.each(plan.rows, fn(line) { io.println("    " <> line) })
  })
}

// 5. Fan-out.

fn fanout_bench() -> Nil {
  let pool = rig.pool(user: "shire", size: 10)
  list.each([1, 5, 20], fn(listeners) {
    io.println(
      "fanout: 200 facts to "
      <> int.to_string(listeners)
      <> " listener(s), one driver",
    )
    let runs =
      list.map([1, 2, 3], fn(_) {
        let clock = memory.clock(at: app.t0())
        let #(started, src, _, _) = counters(pool, listeners, clock)
        list.each(upto(200), fn(i) {
          let assert Applied(Nil) =
            system.send(
              src,
              contract.id("f" <> int.to_string(i)),
              origin.a_test(),
              #("p" <> int.to_string(i % 20), i),
            )
        })
        let #(n, took) = timed(fn() { catch_up(started, 0) })
        let assert True = n == 200 * listeners
        #(
          int.to_float(n) *. 1_000_000.0 /. int.to_float(took),
          int.to_float(took) /. 1000.0 /. 200.0,
        )
      })
    spread("deliveries/s", "", list.map(runs, fn(r) { r.0 }))
    spread("time per fact, all listeners", "ms", list.map(runs, fn(r) { r.1 }))
  })
}

// 6. Armed timers.

fn timers_bench() -> Nil {
  let pool = rig.pool(user: "shire", size: 20)
  io.println("timers: 100,000 armed over 100 minutes, the clock at 1% due")
  let clock = memory.clock(at: app.t0())
  let #(started, src, backend, _) = counters(pool, 0, clock)
  let done = process.new_subject()
  list.each(upto(20), fn(w) {
    process.spawn(fn() {
      list.each(upto(5000), fn(i) {
        let n = { w - 1 } * 5000 + i
        // A due time from 1 to 6000 seconds on.
        let assert Applied(Nil) =
          system.send(
            src,
            contract.id("t" <> int.to_string(n)),
            origin.a_test(),
            #("p" <> int.to_string(n), -{ 1 + n % 6000 }),
          )
      })
      process.send(done, Nil)
    })
  })
  list.each(upto(20), fn(_) {
    let assert Ok(Nil) = process.receive(done, 3_600_000)
  })
  memory.advance(clock, duration.seconds(60))
  let due =
    list.map([1, 2, 3], fn(_) {
      let #(found, t) = timed(fn() { survey_due(backend, clock) })
      let assert Ok(found) = found
      #(int.to_float(t) /. 1000.0, list.length(found))
    })
  spread(
    "due ("
      <> int.to_string({
      let assert [#(_, n), ..] = due
      n
    })
      <> " due)",
    "ms",
    list.map(due, fn(d) { d.0 }),
  )
  let pending =
    list.map([1, 2, 3], fn(_) {
      let #(_, t) = timed(fn() { system.pending(started, at_most: 1000) })
      int.to_float(t) /. 1000.0
    })
  spread("pending", "ms", pending)
  let #(fired, took) = timed(fn() { catch_up(started, 0) })
  io.println(
    "  fired "
    <> int.to_string(fired)
    <> " in "
    <> ms(int.to_float(took) /. 1000.0),
  )
  let wakes =
    list.map([1], fn(_) {
      let #(_, t) = timed(fn() { system.next_wake(started) })
      int.to_float(t) /. 1000.0
    })
  spread("wakes (when the next timer is due)", "ms", wakes)
}

// 7. A partition past a million lines.

fn million_bench() -> Nil {
  let pool = rig.pool(user: "shire", size: 20)
  let clock = memory.clock(at: app.t0())
  let #(started, src, backend, _) = counters(pool, 1, clock)
  let probe = fn(label: String) {
    let turns =
      list.map(upto(50), fn(i) {
        let #(_, t) =
          timed(fn() {
            system.send(
              src,
              contract.id(label <> int.to_string(i)),
              origin.a_test(),
              #("probe", i),
            )
          })
        t
      })
    let #(_, caught) = timed(fn() { catch_up(started, 0) })
    let pendings =
      list.map(upto(5), fn(_) {
        timed(fn() { system.pending(started, at_most: 1000) }).1
      })
    io.println(
      "  "
      <> label
      <> ": turn "
      <> show(stats(turns))
      <> "; pending "
      <> show(stats(pendings))
      <> "; catch-up of 50 "
      <> ms(int.to_float(caught) /. 1000.0),
    )
  }
  io.println(
    "million: one source, one listener caught up, lines added in batches",
  )
  probe("at 0")
  list.each([100_000, 400_000, 500_000], fn(more) {
    let #(_, t) = timed(fn() { bulk_fill(pool, more) })
    io.println(
      "  added "
      <> int.to_string(more)
      <> " lines in "
      <> ms(int.to_float(t) /. 1000.0),
    )
    let #(n, t) = timed(fn() { catch_up(started, 0) })
    io.println(
      "  the listener caught up "
      <> int.to_string(n)
      <> " in "
      <> ms(int.to_float(t) /. 1000.0),
    )
    probe("after " <> int.to_string(more))
  })
  let _ = backend
  Nil
}

/// Add `count` fact lines straight into the source's outbox, over 1,000
/// partitions: what a year of turns would leave.
fn bulk_fill(pool: pog.Connection, count: Int) -> Nil {
  let assert Ok(rows) =
    pog.query(
      "SELECT nspname FROM pg_namespace WHERE nspname LIKE 't%\\_bench\\_src' ORDER BY oid DESC LIMIT 1",
    )
    |> pog.returning({
      use s <- decode.field(0, decode.string)
      decode.success(s)
    })
    |> pog.execute(pool)
  let assert [src] = rows.rows
  let body = codecs.term().encode(#("x", 0))
  let assert Ok(_) =
    pog.query("INSERT INTO " <> src <> ".shire_partitions (partition, written)
       SELECT 'b' || g, 0 FROM generate_series(0, 999) g ON CONFLICT DO NOTHING")
    |> pog.execute(pool)
  let assert Ok(_) =
    pog.query("INSERT INTO " <> src <> ".shire_outbox
         (partition, seq, cause, kind, name, topic, body, root)
       SELECT p.partition, p.written + g / 1000 + 1,
              'bulk', 'fact', 'src', 'other', $1,
              (SELECT root FROM " <> src <> ".shire_outbox LIMIT 1)
       FROM generate_series(0, $2 - 1) g
       JOIN " <> src <> ".shire_partitions p ON p.partition = 'b' || (g % 1000)")
    |> pog.parameter(pog.text(body))
    |> pog.parameter(pog.int(count))
    |> pog.timeout(600_000)
    |> pog.execute(pool)
  // Each partition counts the lines it wrote, as a turn would have.
  let assert Ok(_) =
    pog.query("UPDATE " <> src <> ".shire_partitions p
       SET written = (SELECT max(seq) FROM " <> src <> ".shire_outbox o
                      WHERE o.partition = p.partition)
       WHERE p.partition LIKE 'b%'")
    |> pog.timeout(600_000)
    |> pog.execute(pool)
  Nil
}

// Cleaning up.

/// Drop every schema the benchmarks made in this run.
fn drop_schemas() -> Nil {
  let pool = rig.pool(user: "shire", size: 1)
  let assert Ok(rows) =
    pog.query(
      "SELECT nspname FROM pg_namespace WHERE nspname LIKE 't%\\_bench\\_%'",
    )
    |> pog.returning({
      use s <- decode.field(0, decode.string)
      decode.success(s)
    })
    |> pog.execute(pool)
  list.each(rows.rows, fn(schema) {
    let _ =
      pog.query("DROP SCHEMA " <> schema <> " CASCADE") |> pog.execute(pool)
    Nil
  })
  io.println("dropped " <> int.to_string(list.length(rows.rows)) <> " schemas")
}

/// The backend's heads query over the source's outbox, its places read
/// from the reader's table where the backend passes them as two arrays.
/// The source's timers due now, as `pending` finds them.
fn survey_due(backend: backend.Backend, clock: memory.Clock) {
  let now = memory.now(clock)
  backend.survey(
    contract.name("src"),
    [],
    1000,
    backend.Claim(holder: "bench", now:, until: now),
  )
  |> result.map(fn(survey) {
    list.filter(survey.offers, fn(offer) {
      case offer {
        backend.Ready(work.Fire(_), ..) -> True
        _ -> False
      }
    })
  })
}

/// What a caught-up `pending` asks of the listener's and the source's
/// stores: the survey of the places behind, and the walk past the mark.
fn heads_sql(src: String, reader: String) -> String {
  "SELECT c.* FROM unnest(ARRAY['src']) AS s(source)
CROSS JOIN LATERAL (SELECT p.source, p.partition, p.next, p.upto FROM " <> reader <> ".shire_places p WHERE p.source = s.source AND p.next <= p.upto
  AND NOT p.parked ORDER BY p.since, p.partition LIMIT 100) c;
SELECT o.partition, o.seq FROM " <> src <> ".shire_outbox o, (SELECT tx, partition, seq FROM " <> reader <> ".shire_marks WHERE source = 'src') m
WHERE (o.tx, o.partition, o.seq) > (m.tx, m.partition, m.seq)
  AND o.tx < pg_snapshot_xmin(pg_current_snapshot())::text::bigint
ORDER BY o.tx, o.partition, o.seq LIMIT 512"
}

@external(erlang, "postgres_test_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)

@external(erlang, "postgres_test_ffi", "monotonic_us")
fn monotonic_us() -> Int

@external(erlang, "postgres_test_ffi", "identity")
fn to_dynamic(a: a) -> dynamic.Dynamic

type Proxy

@external(erlang, "postgres_test_ffi", "proxy_start")
fn proxy_start(target: Int) -> #(Int, Proxy)

@external(erlang, "postgres_test_ffi", "proxy_stop")
fn proxy_stop(proxy: Proxy) -> Nil

@external(erlang, "postgres_test_ffi", "proxy_sent")
fn proxy_sent(proxy: Proxy) -> Int
