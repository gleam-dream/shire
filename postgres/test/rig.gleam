//// The backend under test: the Postgres backend on the private test
//// database (`scripts/test-db.sh start`), as the rig shire's scenarios
//// run on (`conformance_test`) and for this package's own tests, with the
//// pools and schemas those tests make. Without a test database, the
//// Postgres runs are skipped and the run says so once; with
//// `SHIRE_REQUIRE_POSTGRES` set, a missing database fails the run
//// instead.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/time/timestamp.{type Timestamp}
import pog
import shire/backend.{type Backend, Backend}
import shire/contract.{type Name}
import shire/memory
import shire/work.{type Work, Deliver, Fire}
import shire_conformance/rig.{type Rig}
import shire_postgres as postgres
import test_run

/// The Postgres backend on the test database, as the scenarios run on it:
/// each backend it makes keeps every state machine it meets in one fresh
/// schema of its own, so state machines share a schema and no two backends
/// share anything.
pub fn postgres() -> Rig {
  rig_of(Shared)
}

/// The Postgres backend as `postgres`, but giving each state machine a
/// fresh schema of its own the first time it meets the state machine.
pub fn postgres_apart() -> Rig {
  rig_of(Apart)
}

/// Where a backend of the rig keeps the state machines it meets.
pub type Arrangement {
  /// All in one schema of the backend's own.
  Shared
  /// Each in a schema of its own.
  Apart
}

fn rig_of(arrangement: Arrangement) -> Rig {
  rig.new(
    backend: fn(clock) {
      postgres_backend_in(arrangement, fn() { memory.now(clock) })
    },
    snapshot: fn(backend, state_machine, partition) {
      postgres.snapshot(of: current(backend), state_machine:, partition:)
      |> result.map(fn(found) {
        let #(recorded, lines, timers) = found
        memory.Snapshot(recorded:, lines:, timers:)
      })
      |> result.map_error(fn(failure) { failure.reason })
    },
  )
}

/// Run `body` with the test database's pool, only when a test database
/// runs.
pub fn on_postgres(body: fn(pog.Connection) -> a) -> Nil {
  case database() {
    Ok(pool) -> {
      labelled("postgres", fn() { body(pool) })
      Nil
    }
    Error(Nil) -> Nil
  }
}

// The test database.

/// The port of the test database.
pub fn port() -> Int {
  getenv("SHIRE_TEST_PGPORT")
  |> result.try(int.parse)
  |> result.unwrap(54_421)
}

/// The test database's shared pool, as its owner, if a test database runs.
/// The first call begins the run (see `test_run`): it takes the run's tag
/// and sweeps what earlier runs left. Call it once before anything runs
/// concurrently, as each `main` does.
pub fn database() -> Result(pog.Connection, Nil) {
  case recall("database") {
    Ok(found) -> found
    Error(Nil) -> {
      let found = case port_open(port(), 500) {
        True -> {
          let shared = pool(user: "shire", size: 10)
          // The tag's lock lives on a connection nothing else uses, so no
          // test that closes or terminates connections can end it.
          let lock = pool(user: "shire", size: 1)
          let tag = test_run.hold_any(lock)
          remember("run", Run(tag:, lock:))
          case test_run.sweep(lock:, pool: shared, own: tag) {
            0 -> Nil
            swept ->
              say(
                "swept "
                <> int.to_string(swept)
                <> " schemas that runs no longer running left",
              )
          }
          Ok(shared)
        }
        False -> {
          let notice =
            "\n*** Postgres tests SKIPPED: no test database on 127.0.0.1:"
            <> int.to_string(port())
            <> " (start one with scripts/test-db.sh start) ***"
          case getenv("SHIRE_REQUIRE_POSTGRES") {
            Ok(_) -> panic as notice
            Error(Nil) -> say(notice)
          }
          Error(Nil)
        }
      }
      remember("database", found)
      found
    }
  }
}

/// A new pool on the test database, as the role `user`, of `size`
/// connections, ready to take queries. It outlives the test that made it.
pub fn pool(user user: String, size size: Int) -> pog.Connection {
  pool_on(port(), user:, size:)
}

/// A pool to a port nothing listens on: every checkout fails.
pub fn dead_pool() -> pog.Connection {
  let config =
    pog.default_config(pool_name: process.new_name("shire_test_pool"))
    |> pog.host("127.0.0.1")
    |> pog.port(free_port())
    |> pog.database("shire_test")
    |> pog.user("shire")
    |> pog.pool_size(1)
  let assert Ok(actor.Started(data: connection, ..)) =
    spawn_holder(fn() { pog.start(config) })
  connection
}

@external(erlang, "postgres_test_ffi", "free_port")
fn free_port() -> Int

/// A new pool, as `pool`, through the port given (a proxy's).
pub fn pool_on(port: Int, user user: String, size size: Int) -> pog.Connection {
  closable_pool_on(port, user:, size:).0
}

/// A new pool, as `pool_on`, with what closes it and its connections: for
/// a run that starts pools again and again.
pub fn closable_pool_on(
  port: Int,
  user user: String,
  size size: Int,
) -> #(pog.Connection, fn() -> Nil) {
  closable_pool_in("shire_test", port, user:, size:)
}

/// A new pool, as `closable_pool_on`, on the database `database` of the
/// test database's server: for a test of what another database's
/// transactions do to the test database's.
pub fn closable_pool_in(
  database: String,
  port: Int,
  user user: String,
  size size: Int,
) -> #(pog.Connection, fn() -> Nil) {
  let name = process.new_name("shire_test_pool")
  let config =
    pog.default_config(pool_name: name)
    |> pog.host("127.0.0.1")
    |> pog.port(port)
    |> pog.database(database)
    |> pog.user(user)
    |> pog.pool_size(size)
  let #(started, close) = spawn_closable(fn() { pog.start(config) })
  let assert Ok(actor.Started(data: connection, ..)) = started
  ready(connection, 50)
  #(connection, close)
}

@external(erlang, "postgres_test_ffi", "spawn_closable")
fn spawn_closable(start: fn() -> a) -> #(a, fn() -> Nil)

fn ready(connection: pog.Connection, tries: Int) -> Nil {
  case pog.query("SELECT 1") |> pog.execute(connection), tries {
    Ok(_), _ -> Nil
    Error(error), 0 ->
      panic as { "the test database answers: " <> string.inspect(error) }
    Error(_), _ -> {
      process.sleep(100)
      ready(connection, tries - 1)
    }
  }
}

/// The run on the test database: its tag, and the connection that holds
/// it.
type Run {
  Run(tag: Int, lock: pog.Connection)
}

fn run() -> Run {
  let assert Ok(_) = database()
  let assert Ok(run) = recall("run")
  run
}

/// Drop what runs no longer running left on the test database: how many
/// schemas.
pub fn sweep() -> Int {
  let assert Ok(pool) = database()
  let Run(tag:, lock:) = run()
  test_run.sweep(lock:, pool:, own: tag)
}

/// Drop every schema this run made, if it made any: what a run's `main`
/// does last.
pub fn finish() -> Nil {
  case recall("database"), recall("run") {
    Ok(Ok(pool)), Ok(Run(tag:, lock:)) -> {
      let began = monotonic_ms()
      let #(dropped, left) = test_run.drop_own(pool, tag)
      let compacted = test_run.compact(lock)
      say(
        "dropped the run's "
        <> int.to_string(dropped)
        <> " schemas"
        <> case left {
          0 -> ""
          left ->
            "; " <> int.to_string(left) <> " left for the next run to sweep"
        }
        <> case compacted {
          True -> ", and compacted the catalogs"
          False -> ""
        }
        <> ", in "
        <> int.to_string(monotonic_ms() - began)
        <> " ms",
      )
    }
    _, _ -> Nil
  }
}

/// How the name of every schema this run makes begins.
pub fn run_prefix() -> String {
  test_run.prefix(run().tag)
}

/// A schema name no other test uses, in this run or any other, named
/// after the run's tag.
pub fn fresh_schema(about: String) -> postgres.Schema {
  let assert Ok(schema) =
    postgres.schema(
      run_prefix() <> int.to_string(unique()) <> "_" <> clean(about),
    )
  schema
}

fn clean(text: String) -> String {
  string.to_graphemes(string.lowercase(text))
  |> list.map(fn(grapheme) {
    case string.contains("abcdefghijklmnopqrstuvwxyz0123456789", grapheme) {
      True -> grapheme
      False -> "_"
    }
  })
  |> string.concat
}

/// A Postgres backend on the test database that keeps every state machine
/// it meets in one fresh schema, installed the first time the backend
/// meets a state machine.
pub fn postgres_backend(clock: fn() -> Timestamp) -> Backend {
  postgres_backend_in(Shared, clock)
}

/// A Postgres backend on the test database, its state machines arranged
/// in fresh schemas as `arrangement` says, each installed the first time
/// the backend meets a state machine of it.
pub fn postgres_backend_in(
  arrangement: Arrangement,
  clock: fn() -> Timestamp,
) -> Backend {
  let assert Ok(pool) = database()
  let table = new_table()
  // The one schema of a shared arrangement, made when first needed.
  let shared = fn() {
    case recall_in(table) {
      Ok(schema) -> schema
      Error(Nil) -> {
        let schema = fresh_schema("shared")
        remember_in(table, schema)
        schema
      }
    }
  }
  let ensure = fn(name: Name) {
    case table_get(table, name) {
      Ok(_) -> Nil
      Error(Nil) -> {
        let schema = case arrangement {
          Shared -> shared()
          Apart -> fresh_schema(contract.name_text(name))
        }
        // Installing a schema already installed changes nothing.
        let assert Ok(Nil) = postgres.install(pool, schema)
        table_put(table, name, postgres.store(name, pool, schema))
      }
    }
  }
  let now = fn() {
    let assert Ok(backend) = postgres.backend(table_values(table), clock)
    backend
  }
  Backend(
    native: identity(Lazy(table, clock)),
    kind: postgres.kind,
    now: clock,
    document: fn(native) { now().document(native) },
    installation: fn(name) {
      ensure(name)
      now().installation(name)
    },
    turn: fn(name, partition, entry, work) {
      ensure(name)
      now().turn(name, partition, entry, work)
    },
    query: fn(name, partition, read) {
      ensure(name)
      now().query(name, partition, read)
    },
    recorded: fn(name, partition, id) {
      ensure(name)
      now().recorded(name, partition, id)
    },
    survey: fn(reader, sources, at_most, claim) {
      ensure(reader)
      list.each(sources, ensure)
      now().survey(reader, sources, at_most, claim)
    },
    walk: fn(source, readings, limit) {
      ensure(source)
      now().walk(source, readings, limit)
    },
    frontier: fn(source) {
      ensure(source)
      now().frontier(source)
    },
    starts: fn(reader, edges) {
      ensure(reader)
      list.each(edges, fn(edge) { ensure(edge.0) })
      now().starts(reader, edges)
    },
    note: fn(reader, walked, claim) {
      ensure(reader)
      now().note(reader, walked, claim)
    },
    heads: fn(source, places) {
      ensure(source)
      now().heads(source, places)
    },
    claim: fn(reader, works, claim) {
      ensure(reader)
      now().claim(reader, works, claim)
    },
    advance: fn(reader, line) {
      ensure(reader)
      now().advance(reader, line)
    },
    offered: fn(reader, line, at) {
      ensure(reader)
      now().offered(reader, line, at)
    },
    begin_call: fn(reader, line, claim) {
      ensure(reader)
      now().begin_call(reader, line, claim)
    },
    release: fn(reader, holder) {
      ensure(reader)
      now().release(reader, holder)
    },
    places: fn(reader, source) {
      ensure(reader)
      now().places(reader, source)
    },
    line: fn(id) {
      ensure(id.of)
      now().line(id)
    },
    next_wake: fn(names, claim) {
      list.each(names, ensure)
      now().next_wake(names, claim)
    },
    watched: fn(reader) {
      ensure(reader)
      now().watched(reader)
    },
    first_after: fn(source, marks) {
      ensure(source)
      now().first_after(source, marks)
    },
    track: fn(work) {
      ensure(owner(work))
      now().track(work)
    },
    keep_track: fn(work, track) {
      ensure(owner(work))
      now().keep_track(work, track)
    },
    unpark: fn(work, track) {
      ensure(owner(work))
      now().unpark(work, track)
    },
    pass_over: fn(work, track, owed) {
      ensure(owner(work))
      now().pass_over(work, track, owed)
    },
    set_aside: fn() { now().set_aside() },
    unread: fn(source, readers) {
      ensure(source)
      now().unread(source, readers)
    },
    contents: fn(name, partition) {
      ensure(name)
      now().contents(name, partition)
    },
    owed: fn(name) {
      ensure(name)
      now().owed(name)
    },
  )
}

type Lazy {
  Lazy(table: Table, clock: fn() -> Timestamp)
}

/// The Postgres backend a lazy one stands for, as it is now.
fn current(backend: Backend) -> Backend {
  let Lazy(table, clock) = from_dynamic(backend.native)
  let assert Ok(backend) = postgres.backend(table_values(table), clock)
  backend
}

fn owner(work: Work) -> Name {
  case work {
    Deliver(reader, _) -> reader
    work.Call(call) -> call.of
    Fire(timer) -> timer.of
  }
}

// Foreign functions.

type Table

@external(erlang, "postgres_test_ffi", "new_table")
fn new_table() -> Table

@external(erlang, "postgres_test_ffi", "table_put")
fn table_put(table: Table, key: Name, value: postgres.Store) -> Nil

@external(erlang, "postgres_test_ffi", "table_get")
fn table_get(table: Table, key: Name) -> Result(postgres.Store, Nil)

@external(erlang, "postgres_test_ffi", "table_values")
fn table_values(table: Table) -> List(postgres.Store)

@external(erlang, "postgres_test_ffi", "table_schema_put")
fn remember_in(table: Table, schema: postgres.Schema) -> Nil

@external(erlang, "postgres_test_ffi", "table_schema_get")
fn recall_in(table: Table) -> Result(postgres.Schema, Nil)

@external(erlang, "postgres_test_ffi", "labelled")
fn labelled(label: String, run: fn() -> a) -> a

@external(erlang, "postgres_test_ffi", "say")
pub fn say(text: String) -> Nil

@external(erlang, "postgres_test_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)

@external(erlang, "postgres_test_ffi", "port_open")
fn port_open(port: Int, timeout: Int) -> Bool

@external(erlang, "postgres_test_ffi", "remember")
fn remember(key: String, value: a) -> Nil

@external(erlang, "postgres_test_ffi", "recall")
fn recall(key: String) -> Result(a, Nil)

@external(erlang, "postgres_test_ffi", "spawn_holder")
fn spawn_holder(start: fn() -> a) -> a

@external(erlang, "postgres_test_ffi", "identity")
fn identity(value: a) -> Dynamic

@external(erlang, "postgres_test_ffi", "identity")
fn from_dynamic(value: Dynamic) -> a

@external(erlang, "postgres_test_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

@external(erlang, "postgres_test_ffi", "unique")
fn unique() -> Int
