//// What Folio knows of the driver's inside, run by `postgres_check`. pog has
//// no limit for the wait for a connection, so Folio checks one out of the
//// pool itself. An update of pog or pgo that changes a shape fails here, and
//// says which, before it can look like a pool that is always busy.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/io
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
}
