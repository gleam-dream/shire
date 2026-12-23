//// What Folio knows of the driver's inside, run by `postgres_check`. pog has
//// no limit for the wait for a connection, so Folio checks one out of the
//// pool itself. An update of pog or pgo that changes a shape fails here, and
//// says which, before it can look like a pool that is always busy.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/string
import installed
import pog

@external(erlang, "folio_test_ffi", "pool_shape")
fn pool_shape(pool: pog.Connection, name: process.Name(pog.Message)) -> Nil

@external(erlang, "folio_test_ffi", "connection_shape")
fn connection_shape(
  connection: pog.Connection,
  name: process.Name(pog.Message),
) -> Nil

@external(erlang, "folio_test_ffi", "raised")
fn raised(work: fn() -> a) -> Dynamic

@external(erlang, "folio_test_ffi", "unknown_pool")
fn unknown_pool() -> Dynamic

@external(erlang, "folio_ffi", "with_connection")
fn with_connection(
  pool: pog.Connection,
  until: Int,
  work: fn(pog.Connection) -> a,
) -> Result(a, Nil)

@external(erlang, "folio_ffi", "driver")
fn driver(work: fn() -> a) -> Result(a, Nil)

@external(erlang, "folio_test_ffi", "other_pool")
fn other_pool() -> pog.Connection

@external(erlang, "folio_test_ffi", "dead")
fn dead(pool: process.Name(pog.Message)) -> Int

@external(erlang, "folio_ffi", "clock")
fn clock() -> Int

pub fn main() -> Nil {
  run(installed.connect("postgres", pog.pool_size(_, 2)))
}

pub fn run(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  pool_shape(pool, name)
  // pog gives the same shape to the function of its own transaction.
  let assert Ok(Nil) =
    pog.transaction(pool, fn(connection) {
      connection_shape(connection, name)
      Ok(Nil)
    })
  // The control: a pool of another shape raises, and is not a lost connection.
  let assert True =
    raised(fn() {
      driver(fn() { with_connection(other_pool(), 0, fn(_) { Nil }) })
    })
    == unknown_pool()
  io.println(
    "postgres: pog's pool, its connection and pgo's checkout have the shapes that Folio uses",
  )
  let known = #([Lost, Lost, Lost], Raised)
  let assert True = driver_raises() == known as string.inspect(driver_raises())
  let assert "{[lost,lost,lost],raised}." = unstarted()
  io.println(
    "postgres: an exception was the driver's in a module of its packages, also in a program that has started none of them, and not in one that is only named like them",
  )
  closed(pool)
}

type Made {
  Lost
  Raised
}

@external(erlang, "folio_test_ffi", "driver_raises")
fn driver_raises() -> #(List(Made), Made)

@external(erlang, "folio_test_ffi", "unstarted")
fn unstarted() -> String

/// The server ends every idle connection, as a restart does. pgo leaves them in
/// the pool, and gives them out again after each failure. Folio throws them
/// away when it meets them: its own work runs, and so does what comes after it.
fn closed(admin: pog.Connection) -> Nil {
  let assert Ok(_) =
    pog.query("CREATE DATABASE closed")
    |> pog.timeout(60_000)
    |> pog.execute(admin)
  let name = installed.connect("closed", pog.pool_size(_, 4))
  let pool = pog.named_connection(name)
  let ask = fn(connection) {
    let assert Ok(_) = pog.query("SELECT 1") |> pog.execute(connection)
    Nil
  }
  let assert 4 = sessions(admin, 100)
  // The pool gives the one that rested longest, so each is used. One that never
  // was does not hear that the server closed it.
  list.each(list.repeat(pool, 8), ask)
  let assert 4 = counted(admin, "pg_terminate_backend(pid)")
  let assert 4 = settled_dead(name, 100)
  let assert Ok(Nil) = with_connection(pool, clock() + 2000, ask)
  let assert 0 = dead(name)
  list.each(list.repeat(pool, 20), ask)
  io.println(
    "postgres: four connections that the server had closed left the pool at the next call, which ran, as did twenty queries after it",
  )
}

/// How many sessions the pool has, waiting for all four.
fn sessions(admin: pog.Connection, left: Int) -> Int {
  case counted(admin, "*") {
    n if n == 4 || left == 0 -> n
    _ -> {
      process.sleep(20)
      sessions(admin, left - 1)
    }
  }
}

fn counted(admin: pog.Connection, what: String) -> Int {
  let assert Ok(pog.Returned(rows: [n], ..)) =
    pog.query(
      "SELECT count("
      <> what
      <> ") FROM pg_stat_activity WHERE datname = 'closed' AND state = 'idle'",
    )
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(admin)
  n
}

fn settled_dead(pool: process.Name(pog.Message), left: Int) -> Int {
  case dead(pool) {
    n if n == 4 || left == 0 -> n
    _ -> {
      process.sleep(10)
      settled_dead(pool, left - 1)
    }
  }
}
