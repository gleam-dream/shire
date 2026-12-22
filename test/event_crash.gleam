//// A program that is killed at each point between the announcement of an event
//// and its delivery. A trigger holds it at the point, and `kill -9` ends it
//// there. A second program then does the rest. `scripts/check` runs it.

import folio/port.{type Postgres}
import folio/runtime.{type Store, Accepted}
import gleam/dynamic/decode as d
import gleam/erlang/process.{type Name}
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import gleam/time/duration
import installed
import owing_check.{insist, until}
import pog
import shop.{type Shop, Order}

type Pool =
  Name(pog.Message)

type Child

@external(erlang, "folio_test_ffi", "child")
fn begin(module: String, name: String, value: String) -> Child

@external(erlang, "folio_test_ffi", "kill")
fn kill(child: Child) -> Nil

@external(erlang, "folio_test_ffi", "env")
fn env(name: String) -> String

const names = ["billing", "shipping"]

type Point {
  Point(
    name: String,
    what: String,
    /// The rows, by table and queue, that the program is about to write.
    held: List(#(String, String)),
    /// What is there after its end: orders, what waits, and how many listeners
    /// have heard.
    orders: Int,
    waits: List(String),
    heard: Int,
  )
}

fn points() -> List(Point) {
  let event = "order_placed"
  let copies = ["order_placed/billing", "order_placed/shipping"]
  let pending = fn(queue) { [#("shop.folio_pending", queue)] }
  let hears = list.map(names, fn(name) { #(name <> ".folio_journal", "hear") })
  let receipts = list.map(copies, fn(copy) { #("shop.folio_journal", copy) })
  [
    Point("turn", "in the announcing turn", pending(event), 0, [], 0),
    Point(
      "copying",
      "in the copying, before the first copy",
      pending("order_placed/billing"),
      1,
      [event],
      0,
    ),
    Point(
      "copies",
      "in the copying, after the first copy",
      pending("order_placed/shipping"),
      1,
      [event],
      0,
    ),
    Point("delivery", "in the listeners' turns", hears, 1, copies, 0),
    Point(
      "receipt",
      "between the listeners' commits and the sender's",
      receipts,
      1,
      copies,
      2,
    ),
  ]
}

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  use point <- list.each(points())
  use <- alone
  crashed(admin, point)
}

@external(erlang, "folio_test_ffi", "alone")
fn alone(scenario: fn() -> Nil) -> Nil

fn crashed(admin: Pool, point: Point) -> Nil {
  let database = "crash_" <> point.name
  installed.execute(admin, "CREATE DATABASE " <> database)
  let pool = installed.connect(database, pog.pool_size(_, 8))
  installed.new(pool, "shop", 1, [shop.orders_table])
  list.each(names, fn(name) {
    installed.new(pool, name, 1, [shop.heard_table(name)])
  })
  // The subscriptions are there before the program begins.
  let #(selling, store) = program(pool)
  installed.execute(
    pool,
    "CREATE FUNCTION public.held() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_advisory_xact_lock(79); RETURN NEW; END $$",
  )
  list.index_map(point.held, fn(row, i) {
    installed.execute(
      pool,
      "CREATE TRIGGER held_"
        <> int.to_string(i)
        <> " BEFORE INSERT ON "
        <> row.0
        <> " FOR EACH ROW WHEN (NEW.machine = '"
        <> row.1
        <> "') EXECUTE FUNCTION public.held()",
    )
  })
  let count = installed.number(pool, _)
  let assert Ok(Nil) =
    pog.transaction(pog.named_connection(pool), fn(gate) {
      let assert Ok(_) =
        pog.query("SELECT pg_advisory_xact_lock(79)::text") |> pog.execute(gate)
      let child = begin("event_crash", "FOLIO_DATABASE", database)
      until("the program at the point", 1000, fn() {
        count(
          "SELECT count(*) FROM pg_locks JOIN pg_stat_activity USING (pid)
             WHERE locktype = 'advisory' AND NOT granted AND datname = current_database()",
        )
        == list.length(point.held)
      })
      kill(child)
      Ok(Nil)
    })
  // The server ends what the program had begun.
  until("the end of its sessions", 1000, fn() {
    count(
      "SELECT count(*) FROM pg_stat_activity
         WHERE datname = current_database() AND application_name = 'child'",
    )
    == 0
  })
  installed.execute(pool, "DROP FUNCTION public.held() CASCADE")
  let found = #(
    count("SELECT count(*) FROM shop.orders"),
    waits(pool),
    heard(count),
  )
  let assert True = found == #(point.orders, point.waits, point.heard)
    as string.inspect(found)

  // The caller asks again, and another program delivers.
  let assert Ok(worker) = runtime.start(store, duration.milliseconds(5))
  let assert Accepted(Nil) = insist(store, "a", selling.place, Order("a", 1))
  until("an empty queue", 1000, fn() { waits(pool) == [] })
  let assert Ok(Nil) = runtime.stop(worker.data)
  let assert 1 = count("SELECT count(*) FROM shop.orders")
  let assert 2 = heard(count)
  io.println(
    "postgres: killed "
    <> point.what
    <> ": left "
    <> int.to_string(point.orders)
    <> " order and "
    <> string.inspect(point.waits)
    <> ", and each listener had the event once",
  )
}

fn waits(pool: Pool) -> List(String) {
  let assert Ok(pog.Returned(_, rows)) =
    pog.query("SELECT machine FROM shop.folio_pending ORDER BY machine")
    |> pog.returning(d.at([0], d.string))
    |> pog.execute(pog.named_connection(pool))
  rows
}

/// How many listeners have heard the order, and none twice.
fn heard(count: fn(String) -> Int) -> Int {
  use sum, name <- list.fold(names, 0)
  sum
  + count("SELECT coalesce(sum(times), 0)::bigint FROM " <> name <> ".heard")
}

fn program(pool: Pool) -> #(Shop(Postgres), Store(Postgres)) {
  let selling = shop.shop(shop.orders_postgres())
  let store = {
    use store, name <- list.fold(
      names,
      installed.open(selling.definition, pool),
    )
    let there = shop.listener(name, shop.heard_postgres())
    let to = installed.open(there.definition, pool)
    let assert Ok(store) =
      runtime.link(store, shop.heard_by(selling, name, there), to:)
    store
  }
  #(selling, store)
}

/// The program that is killed.
pub fn child() -> Nil {
  let pool =
    installed.connect(env("FOLIO_DATABASE"), fn(config) {
      config
      |> pog.pool_size(8)
      |> pog.connection_parameter("application_name", "child")
    })
  let #(selling, store) = program(pool)
  let assert Ok(_) = runtime.start(store, duration.milliseconds(5))
  let assert Accepted(Nil) = insist(store, "a", selling.place, Order("a", 1))
  process.sleep_forever()
}
