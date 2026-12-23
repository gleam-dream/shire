//// Holds a transaction open where it writes a row, so that a check can look at
//// what goes on beside it.

import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/list
import installed
import owing_check.{until}
import pog

type Pool =
  process.Name(pog.Message)

/// Rows with this queue's name wait before they are written in `table`, as long
/// as `held` holds the lock.
pub fn gated(pool: Pool, table: String, queue: String) -> Nil {
  installed.execute(
    pool,
    "CREATE FUNCTION public.gate() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_advisory_xact_lock(78); RETURN NEW; END $$",
  )
  installed.execute(
    pool,
    "CREATE TRIGGER gate BEFORE INSERT ON "
      <> table
      <> " FOR EACH ROW WHEN (NEW.machine = '"
      <> queue
      <> "') EXECUTE FUNCTION public.gate()",
  )
}

/// Do `then` between statements of one session. A transaction of the driver
/// would lose its connection after 5 seconds, which a busy machine needs.
pub fn session(
  pool: Pool,
  before: List(String),
  after: String,
  then: fn() -> a,
) -> a {
  let assert Ok(pog.Returned(_, [database])) =
    pog.query("SELECT current_database()::text")
    |> pog.returning(d.at([0], d.string))
    |> pog.execute(pog.named_connection(pool))
  let alone = installed.connect(database, pog.pool_size(_, 1))
  list.each(before, installed.execute(alone, _))
  let value = then()
  installed.execute(alone, after)
  value
}

/// Do `then` while the rows that wait for this lock cannot be written.
fn shut(pool: Pool, lock: Int, then: fn() -> a) -> a {
  let of = fn(name) {
    "SELECT " <> name <> "(" <> int.to_string(lock) <> ")::text"
  }
  session(pool, [of("pg_advisory_lock")], of("pg_advisory_unlock"), then)
}

fn waiting(pool: Pool) -> Int {
  installed.number(
    pool,
    "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted AND database = (SELECT oid FROM pg_database WHERE datname = current_database())",
  )
}

/// Begin `work`, and once it waits at the gate do `beside`. Gives what `work`
/// came to.
pub fn held(pool: Pool, work: fn() -> a, beside: fn() -> b) -> a {
  let done = process.new_subject()
  shut(pool, 78, fn() {
    process.spawn(fn() { process.send(done, work()) })
    until("the wait at the gate", 500, fn() { waiting(pool) == 1 })
    beside()
  })
  let assert Ok(value) = process.receive(done, 10_000)
  value
}

pub type Child

/// Another program: `child` of this module, with the database in its
/// environment. Its sessions are named `child`.
pub fn begin(module: String, database: String) -> Child {
  child(module, "FOLIO_DATABASE", database)
}

@external(erlang, "folio_test_ffi", "child")
fn child(module: String, name: String, value: String) -> Child

@external(erlang, "folio_test_ffi", "kill")
pub fn kill(child: Child) -> Nil

/// Whether it has not ended by itself, as one does whose store cannot be opened.
@external(erlang, "folio_test_ffi", "running")
pub fn running(child: Child) -> Bool

/// Run a program until it is about to write each of these rows, by table and
/// queue. Then do `beside`, and end the program with `kill -9`.
pub fn killed(
  pool: Pool,
  module: String,
  database: String,
  rows: List(#(String, String)),
  beside: fn() -> Nil,
) -> Nil {
  installed.execute(
    pool,
    "CREATE FUNCTION public.held() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_advisory_xact_lock(79); RETURN NEW; END $$",
  )
  list.index_map(rows, fn(row, i) {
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
  shut(pool, 79, fn() {
    let child = begin(module, database)
    until("the program at the point", 1000, fn() {
      waiting(pool) == list.length(rows)
    })
    beside()
    kill(child)
  })
  // The server ends what the program had begun.
  until("the end of its sessions", 1000, fn() {
    installed.number(
      pool,
      "SELECT count(*) FROM pg_stat_activity
         WHERE datname = current_database() AND application_name = 'child'",
    )
    == 0
  })
  installed.execute(pool, "DROP FUNCTION public.held() CASCADE")
}
