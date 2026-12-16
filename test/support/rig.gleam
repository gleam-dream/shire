//// Test support: one test body, run on each backend. `each` runs it on the
//// memory backend, then on the Postgres backend when a test database runs
//// (`scripts/test-db.sh start`); without one, the Postgres runs are skipped
//// and the run says so once. With `CANTON_REQUIRE_POSTGRES` set, a missing
//// database fails the run instead.

import canton/backend.{type Backend, Backend}
import canton/contract.{
  type Codec, type Name, type Partition, Codec, DecodeError,
}
import canton/memory
import canton/postgres
import canton/storage.{type Storage}
import canton/work.{type Work, Deliver, Fire}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/time/timestamp.{type Timestamp}
import pog

/// A backend a test runs on.
pub type Rig {
  Memory
  Postgres
}

/// Run `body` on each backend.
pub fn each(body: fn(Rig) -> a) -> Nil {
  labelled("memory", fn() { body(Memory) })
  case database() {
    Ok(_) -> {
      labelled("postgres", fn() { body(Postgres) })
      Nil
    }
    Error(Nil) -> Nil
  }
}

/// Run `body` with the test database's pool, only when a test database
/// runs: for what only Postgres can show.
pub fn on_postgres(body: fn(pog.Connection) -> a) -> Nil {
  case database() {
    Ok(pool) -> {
      labelled("postgres", fn() { body(pool) })
      Nil
    }
    Error(Nil) -> Nil
  }
}

/// A fresh backend of the rig, on the manual clock `clock`. On Postgres,
/// each context gets a fresh schema of its own the first time the backend
/// meets it, so no two backends share anything.
pub fn backend(rig: Rig, clock: memory.Clock) -> Backend {
  case rig {
    Memory -> memory.backend(clock)
    Postgres -> postgres_backend(fn() { memory.now(clock) })
  }
}

/// A storage of the rig: values on memory, a document on Postgres.
pub fn storage(rig: Rig, initial: state) -> Storage(state, command, change) {
  case rig {
    Memory -> memory.storage(initial)
    Postgres -> postgres.document(codec: term(), initial:)
  }
}

/// What a partition holds outside its storage, on either backend.
pub fn snapshot(
  rig: Rig,
  of backend: Backend,
  context context: Name,
  partition partition: Partition,
) -> Result(memory.Snapshot, memory.NotMemory) {
  case rig {
    Memory -> memory.snapshot(of: backend, context:, partition:)
    Postgres -> {
      let assert Ok(#(recorded, lines, timers)) =
        postgres.snapshot(of: current(backend), context:, partition:)
      Ok(memory.Snapshot(recorded:, lines:, timers:))
    }
  }
}

/// Any value as a text, and back: a codec for states in tests.
pub fn term() -> Codec(a) {
  Codec(encode: encode_term, decode: fn(text) {
    decode_term(text) |> result.replace_error(DecodeError("not a term"))
  })
}

// The test database.

/// The port of the test database.
pub fn port() -> Int {
  getenv("CANTON_TEST_PGPORT")
  |> result.try(int.parse)
  |> result.unwrap(54_421)
}

/// The test database's shared pool, as its owner, if a test database runs.
pub fn database() -> Result(pog.Connection, Nil) {
  case recall("database") {
    Ok(found) -> found
    Error(Nil) -> {
      let found = case port_open(port(), 500) {
        True -> Ok(pool(user: "canton", size: 10))
        False -> {
          let notice =
            "\n*** Postgres tests SKIPPED: no test database on 127.0.0.1:"
            <> int.to_string(port())
            <> " (start one with scripts/test-db.sh start) ***"
          case getenv("CANTON_REQUIRE_POSTGRES") {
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

/// A new pool, as `pool`, through the port given (a proxy's).
/// A pool to a port nothing listens on: every checkout fails.
pub fn dead_pool() -> pog.Connection {
  let config =
    pog.default_config(pool_name: process.new_name("canton_test_pool"))
    |> pog.host("127.0.0.1")
    |> pog.port(free_port())
    |> pog.database("canton_test")
    |> pog.user("canton")
    |> pog.pool_size(1)
  let assert Ok(actor.Started(data: connection, ..)) =
    spawn_holder(fn() { pog.start(config) })
  connection
}

@external(erlang, "canton_test_ffi", "free_port")
fn free_port() -> Int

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
  let name = process.new_name("canton_test_pool")
  let config =
    pog.default_config(pool_name: name)
    |> pog.host("127.0.0.1")
    |> pog.port(port)
    |> pog.database("canton_test")
    |> pog.user(user)
    |> pog.pool_size(size)
  let #(started, close) = spawn_closable(fn() { pog.start(config) })
  let assert Ok(actor.Started(data: connection, ..)) = started
  ready(connection, 50)
  #(connection, close)
}

@external(erlang, "canton_test_ffi", "spawn_closable")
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

/// A schema name no other test uses, in this run or any other.
pub fn fresh_schema(about: String) -> postgres.Schema {
  let run = case recall("run") {
    Ok(run) -> run
    Error(Nil) -> {
      let run = int.to_base36(int.random(1_000_000_000)) |> string.lowercase
      remember("run", run)
      run
    }
  }
  let assert Ok(schema) =
    postgres.schema(
      "t" <> run <> "_" <> int.to_string(unique()) <> "_" <> clean(about),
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

/// A Postgres backend on the test database that gives each context a fresh
/// schema, installed the first time the backend meets the context.
pub fn postgres_backend(clock: fn() -> Timestamp) -> Backend {
  let assert Ok(pool) = database()
  let table = new_table()
  let ensure = fn(name: Name) {
    case table_get(table, name) {
      Ok(_) -> Nil
      Error(Nil) -> {
        let schema = fresh_schema(contract.name_text(name))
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
    claim: fn(reader, places, timers, calls, claim) {
      ensure(reader)
      now().claim(reader, places, timers, calls, claim)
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

@external(erlang, "canton_test_ffi", "new_table")
fn new_table() -> Table

@external(erlang, "canton_test_ffi", "table_put")
fn table_put(table: Table, key: Name, value: postgres.Store) -> Nil

@external(erlang, "canton_test_ffi", "table_get")
fn table_get(table: Table, key: Name) -> Result(postgres.Store, Nil)

@external(erlang, "canton_test_ffi", "table_values")
fn table_values(table: Table) -> List(postgres.Store)

@external(erlang, "canton_test_ffi", "encode_term")
fn encode_term(value: a) -> String

@external(erlang, "canton_test_ffi", "decode_term")
fn decode_term(text: String) -> Result(a, Nil)

@external(erlang, "canton_test_ffi", "labelled")
fn labelled(label: String, run: fn() -> a) -> a

@external(erlang, "canton_test_ffi", "say")
pub fn say(text: String) -> Nil

@external(erlang, "canton_test_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)

@external(erlang, "canton_test_ffi", "port_open")
fn port_open(port: Int, timeout: Int) -> Bool

@external(erlang, "canton_test_ffi", "remember")
fn remember(key: String, value: a) -> Nil

@external(erlang, "canton_test_ffi", "recall")
fn recall(key: String) -> Result(a, Nil)

@external(erlang, "canton_test_ffi", "spawn_holder")
fn spawn_holder(start: fn() -> a) -> a

@external(erlang, "canton_test_ffi", "identity")
fn identity(value: a) -> Dynamic

@external(erlang, "canton_test_ffi", "identity")
fn from_dynamic(value: Dynamic) -> a

@external(erlang, "canton_ffi", "unique")
fn unique() -> Int
