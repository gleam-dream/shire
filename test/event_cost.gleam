//// What an announcement costs its turn, and what the copying costs a worker, by
//// the number of listeners. `scripts/qualify` runs it, and it holds nothing to a
//// number: the machine decides those.

import folio/port.{type Postgres}
import folio/runtime
import folio/telemetry
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/time/duration
import installed
import pog
import shop.{type Shop, Order}

@external(erlang, "folio_test_ffi", "micros")
fn micros() -> Int

type Pool =
  process.Name(pog.Message)

type Store =
  runtime.Store(Postgres)

/// How long each kind of call is measured.
const ms = 4000

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  let selling = shop.shop(shop.orders_postgres())
  use listeners <- list.each([0, 1, 10])
  let database = "cost_" <> int.to_string(listeners)
  installed.execute(admin, "CREATE DATABASE " <> database)
  let pool = installed.connect(database, pog.pool_size(_, 20))
  installed.new(pool, "shop", 1, [shop.orders_table])
  let say = fn(what) {
    io.println("cost: " <> int.to_string(listeners) <> " listeners, " <> what)
  }
  installed.execute(
    pool,
    "INSERT INTO shop.folio_subscriptions SELECT 'order_placed', 'l' || i, ARRAY['l' || i], 'l' || i || '.hear', 0 FROM generate_series(1, "
      <> int.to_string(listeners)
      <> ") i",
  )
  let told = process.new_subject()
  let plain = installed.open(selling.definition, pool)
  let store = installed.observed(plain, process.send(told, _))
  alone(selling, plain, "warm", ms / 4)
  let from = wal(pool)
  let times = alone(selling, plain, "alone", ms)
  let written = wal(pool) - from
  say(
    "one caller: median "
    <> pct(times, 50)
    <> " us, p95 "
    <> pct(times, 95)
    <> " us, "
    <> int.to_string(written / list.length(times))
    <> " bytes of WAL a turn",
  )
  crowd(selling, store, told, ms, "16 callers", say)
  copied(pool, store, told, say)
  case listeners {
    0 -> orphans(pool, plain, say)
    _ -> Nil
  }
}

fn wal(pool: Pool) -> Int {
  installed.number(pool, "SELECT (pg_current_wal_insert_lsn() - '0/0')::bigint")
}

/// What a poll takes beside copies that no process has a link for.
fn orphans(pool: Pool, store: Store, say) -> Nil {
  use rows <- list.each([0, 10_000, 100_000])
  installed.execute(pool, "DELETE FROM shop.folio_pending")
  installed.execute(
    pool,
    "INSERT INTO shop.folio_pending (id, due, machine, command) SELECT 'work:' || i, i, 'order_placed/gone', '' FROM generate_series(1, "
      <> int.to_string(rows)
      <> ") i",
  )
  installed.execute(pool, "ANALYZE shop.folio_pending")
  let times = {
    use _ <- list.map(list.repeat(Nil, 40))
    let from = micros()
    let assert Ok([]) = runtime.ready(store, 16)
    micros() - from
  }
  say(
    "a poll beside "
    <> int.to_string(rows)
    <> " copies that nobody takes: median "
    <> pct(times, 50)
    <> " us",
  )
}

fn one(selling: Shop(Postgres), store: Store, id: String) -> Int {
  let from = micros()
  let assert Ok(_) = runtime.submit(store, id, selling.place, Order(id, 1))
  micros() - from
}

fn alone(selling, store, prefix: String, ms: Int) -> List(Int) {
  many(selling, store, prefix, 1, micros() + ms * 1000, [])
}

fn many(selling, store, prefix, n, end, seen) -> List(Int) {
  case micros() > end {
    True -> seen
    False -> {
      let took = one(selling, store, prefix <> "-" <> int.to_string(n))
      many(selling, store, prefix, n + 1, end, [took, ..seen])
    }
  }
}

fn crowd(selling, store, told, ms, what, say) -> Nil {
  let _ = conflicts(told, 0, 0)
  let done = process.new_subject()
  let end = micros() + ms * 1000
  let started = micros()
  let crowd = list.repeat(Nil, 16) |> list.index_map(fn(_, i) { i })
  list.each(crowd, fn(i) {
    process.spawn(fn() {
      process.send(
        done,
        many(selling, store, "crowd" <> int.to_string(i), 1, end, []),
      )
    })
  })
  let times =
    list.flat_map(crowd, fn(_) {
      let assert Ok(times) = process.receive(done, 60_000)
      times
    })
  let took = micros() - started
  let #(calls, again) = conflicts(told, 0, 0)
  say(
    what
    <> ": "
    <> int.to_string(list.length(times) * 1_000_000 / took)
    <> " turns/s, median "
    <> pct(times, 50)
    <> " us, p95 "
    <> pct(times, 95)
    <> " us, "
    <> int.to_string(again)
    <> " conflicts in "
    <> int.to_string(calls)
    <> " turns",
  )
}

/// The calls that the observer told of, and how often they ran into another.
fn conflicts(told, calls: Int, again: Int) -> #(Int, Int) {
  case process.receive(told, 200) {
    Error(Nil) -> #(calls, again)
    Ok(telemetry.Called(call: telemetry.Upkeep, ..)) ->
      conflicts(told, calls, again)
    Ok(telemetry.Called(conflicts: c, ..)) ->
      conflicts(told, calls + 1, again + c.serialization + c.deadlock + c.lock)
    Ok(telemetry.Dropped(n)) -> conflicts(told, calls + n, again)
    Ok(_) -> conflicts(told, calls, again)
  }
}

/// How long one worker takes to copy what the turns left. Nobody takes the
/// copies.
fn copied(pool: Pool, store: Store, told, say) -> Nil {
  let left = fn() {
    installed.number(
      pool,
      "SELECT count(*) FROM shop.folio_pending WHERE machine = 'order_placed'",
    )
  }
  case left() {
    0 -> Nil
    events -> {
      let from = micros()
      let before = wal(pool)
      let assert Ok(worker) = runtime.start(store, duration.milliseconds(5))
      process.sleep(4000)
      let assert Ok(Nil) = runtime.stop(worker.data)
      let took = micros() - from
      let copied = events - left()
      let written = wal(pool) - before
      let #(calls, again) = conflicts(told, 0, 0)
      say(
        "one worker copied "
        <> int.to_string(copied * 1_000_000 / took)
        <> " events/s, "
        <> int.to_string(written / int.max(copied, 1))
        <> " bytes of WAL each, "
        <> int.to_string(again)
        <> " conflicts in "
        <> int.to_string(calls)
        <> " deliveries",
      )
    }
  }
}

pub fn pct(times: List(Int), part: Int) -> String {
  let sorted = list.sort(times, int.compare)
  list.drop(sorted, list.length(sorted) * part / 100)
  |> list.first
  |> result.unwrap(0)
  |> int.to_string
}
