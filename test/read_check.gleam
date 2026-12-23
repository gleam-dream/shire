//// `runtime.read` on PostgreSQL, run by `postgres_check`: one snapshot that
//// cannot write, the release fence, another attempt after a lost connection,
//// and a session as it was. The driver's own raises are in the example
//// `boundary_faults`.

import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import installed
import pog
import shire/codec
import shire/context
import shire/error
import shire/port.{type Db, type Failure, type Postgres, type Step}
import shire/runtime.{Accepted}
import shire/workflow.{type Address}

@external(erlang, "shire_test_ffi", "count")
fn count(key: String) -> Int

@external(erlang, "shire_test_ffi", "raises")
fn raises(work: fn() -> a) -> Bool

/// The driver reports each connection that ends to the log.
@external(erlang, "shire_test_ffi", "quietly")
fn quietly(work: fn() -> a) -> a

const insert = "INSERT INTO reads.words (word) VALUES ($1)"

/// A context that keeps the words it is given.
fn words() -> #(context.Definition(Postgres), Address(String, Nil, Nil)) {
  let ctx = context.new("reads") |> context.revision(1)
  let #(ctx, keep) =
    workflow.apart(
      ctx,
      "keep",
      identity: codec.text,
      command: codec.text,
      key: fn(word) { word },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        keep,
        port.postgres(
          load: fn(_, _) { Ok(#(Nil, Nil)) },
          save: fn(db, s: Step(String, Nil, Nil)) {
            use db <- port.wrote(db, rows: 1)
            pog.query(insert)
            |> pog.parameter(pog.text(s.command))
            |> pog.execute(db)
          },
        ),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  #(definition, keep)
}

fn number(db: Db(access), sql: String) -> Result(Int, Failure) {
  use db <- port.one(db)
  pog.query(sql)
  |> pog.returning(d.at([0], d.int))
  |> pog.execute(db)
}

fn size(db: Db(access)) -> Result(Int, Failure) {
  // Unqualified: a read resolves names as a port does.
  number(db, "SELECT count(*) FROM words")
}

pub fn run(
  look: process.Name(pog.Message),
  connect: fn(fn(pog.Config) -> pog.Config) -> process.Name(pog.Message),
) -> Nil {
  installed.new(look, "reads", 1, [
    "CREATE TABLE reads.words (word text PRIMARY KEY)",
  ])
  let #(definition, keep) = words()
  // One connection: what a read spoils, the next call meets.
  let pool = connect(pog.pool_size(_, 1))
  let untouched = settings(pool)
  let s = installed.open(definition, pool)
  let assert Ok(#(_, Accepted(Nil))) = runtime.submit(s, "one", keep, "one")
  let assert Ok(1) = runtime.read(s, size)

  // Both queries see what was committed when the read began.
  let assert Ok(#(1, 1)) =
    runtime.read(s, fn(db) {
      use before <- result.try(size(db))
      installed.execute(look, "INSERT INTO reads.words VALUES ('beside')")
      use after <- result.map(size(db))
      #(before, after)
    })
  let assert Ok(2) = runtime.read(s, size)

  // A read has no `wrote`. PostgreSQL refuses a write through another function,
  // also one whose failure is dropped.
  let write = fn(db) {
    pog.query(insert) |> pog.parameter(pog.text("written")) |> pog.execute(db)
  }
  let assert Error(error.Storage("25006")) =
    runtime.read(s, port.rows(_, write))
  let assert Error(error.Storage("25006")) =
    runtime.read(s, fn(db) {
      let _ = port.rows(db, write)
      Ok(Nil)
    })
  let assert Ok(2) = runtime.read(s, size)

  // It fails as a port does.
  let assert Error(error.Port("read 0 rows, expected 1")) =
    runtime.read(s, number(_, "SELECT 1 WHERE false"))
  let assert Error(error.Storage("42P01")) =
    runtime.read(s, number(_, "SELECT 1 FROM reads.missing"))
  let assert True =
    raises(fn() { runtime.read(s, fn(_) { panic as "a raise in a read" }) })
  let assert True = settings(pool) == untouched as string.inspect(untouched)

  retried(definition, connect(pog.pool_size(_, 4)))

  // A handle of another release is refused, and asks nothing.
  installed.release(look, "reads", 2, ["DROP TABLE reads.words"])
  let assert Error(error.SchemaChanged) =
    runtime.read(s, fn(_) { panic as "read behind the fence" })
  let assert True = settings(pool) == untouched
  io.println(
    "postgres: a read saw one snapshot, could not write, was tried again after contention and a lost connection, was refused after a release, and left its session as it was",
  )
}

/// Contention and a lost connection, as they reach the function.
fn retried(
  definition: context.Definition(Postgres),
  pool: process.Name(pog.Message),
) -> Nil {
  let s = installed.open(definition, pool)
  use <- quietly
  use #(label, statement) <- list.each([
    #(
      "read contention",
      "DO $$ BEGIN RAISE EXCEPTION 'raised' USING ERRCODE='40001'; END $$",
    ),
    #(
      "read terminated",
      "SELECT pg_catalog.pg_terminate_backend(pg_catalog.pg_backend_pid())::text",
    ),
  ])
  let assert Ok(2) =
    runtime.read(s, fn(db) {
      case count(label) {
        1 ->
          port.rows(db, fn(db) {
            pog.query(statement)
            |> pog.execute(db)
          })
          |> result.replace(0)
        _ -> size(db)
      }
    })
    as label
  let assert 3 = count(label) as label
  // Until the pool has replaced the connection.
  process.sleep(100)
}

/// What a transaction of Shire's sets, as the pool's session has it now.
pub fn settings(pool: process.Name(pog.Message)) -> List(String) {
  let assert Ok(pog.Returned(_, [found])) =
    pog.query(
      "SELECT ARRAY[current_setting('search_path'), current_setting('lock_timeout'),
        current_setting('statement_timeout'), coalesce(current_setting('shire.turn', true), ''),
        current_setting('transaction_isolation'), current_setting('transaction_read_only'),
        current_setting('idle_in_transaction_session_timeout')]",
    )
    |> pog.returning(d.at([0], d.list(d.string)))
    |> pog.execute(pog.named_connection(pool))
  found
}
