//// The release fence at its edges: a snapshot older than the release, names
//// that change every few milliseconds, a name held for longer than callers
//// wait, two releases to one number, and the application role's grants.
//// `upgrade_safety` holds what the fence is for.

import check
import folio/codec
import folio/context
import folio/error
import folio/port.{type Postgres}
import folio/runtime
import folio/workflow.{type Address}
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option
import gleam/otp/actor
import gleam/result
import gleam/time/duration
import pog
import releases
import timing

@external(erlang, "check_ffi", "micros")
fn micros() -> Int

pub fn main() -> Nil {
  let admin = check.connect()
  snapshot(admin)
  flipping(admin)
  stalled(admin)
  numbered(admin)
  role(admin)
}

type Tick {
  Tick(
    definition: context.Definition(Postgres),
    tick: Address(String, Int, Nil),
  )
}

/// Each turn reads which revision the data is at, reports a turn whose data
/// is of another revision than its code, and counts itself. The command
/// `twice` sends another.
const tables = [
  "CREATE TABLE $s.at (revision bigint NOT NULL)",
  "INSERT INTO $s.at VALUES (0)",
  "CREATE TABLE $s.ticks (id text PRIMARY KEY, n bigint NOT NULL)",
]

fn ticks(schema: String, revision: Int, wrong: process.Subject(Int)) -> Tick {
  let ctx = context.new(schema) |> context.revision(revision)
  let #(ctx, tick) =
    workflow.apart(
      ctx,
      "tick",
      identity: codec.text,
      command: codec.text,
      key: fn(id) { id },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let counted =
    port.postgres(
      load: fn(db, id) {
        use at <- result.try(
          port.one(
            db,
            int_query(_, "SELECT revision FROM " <> schema <> ".at", []),
          ),
        )
        case at == revision {
          True -> Nil
          False -> process.send(wrong, at)
        }
        use n <- result.map(
          port.optional(
            db,
            int_query(_, "SELECT n FROM " <> schema <> ".ticks WHERE id=$1", [
              pog.text(id),
            ]),
          ),
        )
        #(option.unwrap(n, 0), Nil)
      },
      save: fn(db, s) {
        port.wrote(
          db,
          int_query(
            _,
            "INSERT INTO "
              <> schema
              <> ".ticks (id,n) VALUES ($1,$2) ON CONFLICT (id) DO UPDATE SET n=excluded.n RETURNING n",
            [pog.text(s.command), pog.int(s.after)],
          ),
          rows: 1,
        )
      },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        tick,
        counted,
        decide: fn(n, _, _, _) { workflow.Accept(n + 1, Nil) },
        evolve: fn(n, _) { n + 1 },
        react: fn(s, _) {
          case s.command {
            "twice" -> [workflow.send(tick, "again")]
            _ -> []
          }
        },
      ),
    )
    |> context.build
  Tick(definition, tick)
}

fn int_query(
  db: pog.Connection,
  query: String,
  values: List(pog.Value),
) -> Result(pog.Returned(Int), pog.QueryError) {
  list.fold(values, pog.query(query), pog.parameter)
  |> pog.returning(d.at([0], d.int))
  |> pog.execute(db)
}

fn install(db: pog.Connection, schema: String) -> Nil {
  releases.install(db, schema, tables)
}

/// The data that moves with the name.
fn data(to: Int) -> List(String) {
  ["UPDATE $s.at SET revision=" <> int.to_string(to)]
}

fn move(db: pog.Connection, schema: String, from: Int, to: Int) -> Nil {
  releases.release(db, schema, from, to, data(to))
}

fn drained(subject: process.Subject(a), count: Int) -> Int {
  case process.receive(subject, 0) {
    Ok(_) -> drained(subject, count + 1)
    Error(Nil) -> count
  }
}

// --- a snapshot older than the release -------------------------------------

/// The turn takes its snapshot, then waits for the engine's name while the
/// release it is written for commits. Its names resolve, but its snapshot
/// holds the previous revision's data, so the attempt runs again.
pub fn snapshot(admin: process.Name(pog.Message)) -> Nil {
  let db = pog.named_connection(admin)
  let schema = "fence_snapshot"
  install(db, schema)
  let wrong = process.new_subject()
  let one = ticks(schema, 1, wrong)
  move(db, schema, 0, 1)
  let assert Ok(s) = runtime.open(one.definition, connect("folio_test", 1))
  move(db, schema, 1, 0)
  let reply = process.new_subject()
  let assert Ok(Nil) =
    releases.held(
      db,
      schema,
      0,
      1,
      ["LOCK TABLE $s.folio_engine_5 IN ACCESS EXCLUSIVE MODE", ..data(1)],
      fn() {
        process.spawn(fn() {
          process.send(reply, runtime.submit(s, "early", one.tick, "x"))
        })
        releases.blocked(db, schema, "folio_engine_5")
        Ok(Nil)
      },
    )
  let assert Ok(#(_, runtime.Accepted(1))) = releases.answer(reply)
  let assert 0 = drained(wrong, 0)
  io.println(
    "Snapshot: a turn whose snapshot was older than its release ran again on the release's data",
  )
}

// --- names that keep changing ----------------------------------------------

type Count {
  Count(served: Int, refused: Int, busy: Int)
}

/// Twelve callers on two revisions while the name moves between them.
pub fn flipping(admin: process.Name(pog.Message)) -> Nil {
  let db = pog.named_connection(admin)
  let schema = "fence_flips"
  install(db, schema)
  let wrong = process.new_subject()
  let zero = ticks(schema, 0, wrong)
  let one = ticks(schema, 1, wrong)
  let assert Ok(s0) = runtime.open(zero.definition, connect("folio_test", 6))
  move(db, schema, 0, 1)
  let assert Ok(s1) = runtime.open(one.definition, connect("folio_test", 6))
  let until = micros() + 3_000_000
  let callers =
    list.repeat([#(s0, zero), #(s1, one)], 6)
    |> list.flatten
    |> list.index_map(fn(caller, i) {
      let #(store, app) = caller
      releases.spawn(fn() {
        calls(store, app, int.to_string(i), 0, until, Count(0, 0, 0))
      })
    })
  let flips = flip(db, schema, 1, 0, until, 0)
  let total =
    list.map(callers, releases.answer)
    |> list.fold(Count(0, 0, 0), fn(a, b) {
      Count(a.served + b.served, a.refused + b.refused, a.busy + b.busy)
    })
  let assert True = flips > 20 && total.served > 20 && total.refused > 20
  let assert 0 = drained(wrong, 0)
  io.println(
    "Flips: over "
    <> int.to_string(flips)
    <> " releases up and down, "
    <> int.to_string(total.served)
    <> " turns were served and "
    <> int.to_string(total.refused)
    <> " refused, none on the other revision's data",
  )
}

fn flip(
  db: pog.Connection,
  schema: String,
  from: Int,
  to: Int,
  until: Int,
  flips: Int,
) -> Int {
  case micros() > until {
    True -> flips
    False -> {
      move(db, schema, from, to)
      process.sleep(3)
      flip(db, schema, to, from, until, flips + 1)
    }
  }
}

fn calls(
  store: runtime.Store(Postgres),
  app: Tick,
  caller: String,
  n: Int,
  until: Int,
  count: Count,
) -> Count {
  case micros() > until {
    True -> count
    False -> {
      let id = caller <> "-" <> int.to_string(n)
      let count = case runtime.submit(store, id, app.tick, caller) {
        Ok(_) -> Count(..count, served: count.served + 1)
        Error(error.SchemaChanged) -> Count(..count, refused: count.refused + 1)
        Error(fault) -> {
          let assert error.Busy = fault
          Count(..count, busy: count.busy + 1)
        }
      }
      calls(store, app, caller, n + 1, until, count)
    }
  }
}

// --- a name held for longer than callers wait ------------------------------

/// How long the name is held. The driver closes the migration's connection
/// after five seconds, and PostgreSQL holds the lock until its statement
/// ends: what a release without the two timeouts does.
const held_ms = 7000

/// Two nodes of 16 connections and 32 callers, and a worker with a due item,
/// behind one held name.
pub fn stalled(admin: process.Name(pog.Message)) -> Nil {
  let db = pog.named_connection(admin)
  let schema = "fence_stall"
  install(db, schema)
  let app = ticks(schema, 0, process.new_subject())
  // The callers' sessions are counted by their role.
  releases.execute(db, "CREATE ROLE fence_node LOGIN SUPERUSER")
  let nodes =
    list.map(["a", "b"], fn(_) {
      let assert Ok(store) =
        runtime.open(app.definition, connect("fence_node", 16))
      // Less than the name is held.
      runtime.within(store, duration.milliseconds(3000))
    })
  let assert [first, ..] = nodes
  let assert Ok(_) = runtime.submit(first, "due", app.tick, "twice")
  let before = backends(db)
  let assert 32 = before
  // The migration has a connection of its own.
  let holder = pog.named_connection(connect("folio_test", 1))
  let started = micros()
  let _ =
    process.spawn(fn() {
      pog.transaction(holder, fn(tx) {
        releases.execute(
          tx,
          "ALTER VIEW fence_stall.folio_revision_0 RENAME TO folio_revision_1",
        )
        pog.query(
          "SELECT pg_sleep(" <> int.to_string(held_ms) <> "/1000.0)::text",
        )
        |> pog.execute(tx)
      })
    })
  process.sleep(100)
  let assert Ok(worker) = runtime.start(first, duration.milliseconds(20))
  let until = started + held_ms * 1000
  let callers =
    list.flat_map(nodes, fn(store) { list.repeat(store, 32) })
    |> list.index_map(fn(store, i) {
      releases.spawn(fn() {
        let caller = "c" <> int.to_string(i)
        calls(store, app, caller, 0, until, Count(0, 0, 0))
      })
    })
  // Past the driver's five seconds, the callers' closed connections would
  // still be waiting for the name.
  process.sleep(6200)
  let assert True = micros() < until
  let assert True = backends(db) <= before
  let assert #(1, 0) = pending(db)
  let total =
    list.map(callers, releases.answer)
    |> list.fold(0, fn(busy, count) {
      let assert 0 = count.refused
      busy + count.busy
    })
  let assert True = total > 0
  // The name is free, unchanged: everything is served again.
  list.index_map(nodes, fn(store, i) {
    let assert Ok(#(_, runtime.Accepted(_))) =
      runtime.submit(store, "after-" <> int.to_string(i), app.tick, "after")
  })
  delivered(db, 400)
  let assert Ok(Nil) = runtime.stop(worker.data)
  let assert 1 =
    releases.number(db, "SELECT n FROM fence_stall.ticks WHERE id='again'")
  io.println(
    "Stall: behind a name held for 7 s, 64 callers got only Busy, no connection was left behind, and a worker counted no failure and then delivered",
  )
}

/// A pool of its own. The whole module stays below the hundred connections a
/// cluster allows.
fn connect(role: String, size: Int) -> process.Name(pog.Message) {
  let name = process.new_name("folio_fence")
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.user(role)
    |> pog.database(check.own_database())
    |> pog.host(check.socket())
    |> pog.port(5432)
    |> pog.pool_size(size)
    |> pog.start
  name
}

fn backends(db: pog.Connection) -> Int {
  releases.number(
    db,
    "SELECT count(*) FROM pg_stat_activity WHERE usename='fence_node'",
  )
}

/// Items pending, and those with a failure counted.
fn pending(db: pog.Connection) -> #(Int, Int) {
  #(
    releases.number(db, "SELECT count(*) FROM fence_stall.folio_pending"),
    releases.number(
      db,
      "SELECT count(*) FROM fence_stall.folio_pending WHERE failures>0 OR paused",
    ),
  )
}

/// The worker's backoff grew while its polls failed.
fn delivered(db: pog.Connection, tries: Int) -> Nil {
  case pending(db), tries {
    #(0, _), _ -> Nil
    _, 0 -> panic as "the due item was not delivered"
    _, _ -> {
      process.sleep(25)
      delivered(db, tries - 1)
    }
  }
}

// --- two releases to one number --------------------------------------------

pub fn numbered(admin: process.Name(pog.Message)) -> Nil {
  let db = pog.named_connection(admin)
  let schema = "fence_number"
  install(db, schema)
  let second = process.new_subject()
  let assert Ok(Nil) =
    releases.held(db, schema, 0, 1, data(1), fn() {
      process.spawn(fn() {
        process.send(second, releases.apply(db, schema, 0, 1, data(1)))
      })
      releases.blocked(db, schema, "folio_revision_0")
      Ok(Nil)
    })
  let assert Error(pog.TransactionRolledBack(pog.PostgresqlError("42P01", _, _))) =
    releases.answer(second)
  let assert Ok(_) =
    runtime.open(ticks(schema, 1, process.new_subject()).definition, admin)
  io.println("Number: of two releases to one revision, the second failed whole")
}

// --- the application role --------------------------------------------------

/// A context installed by its migration files, under a role with exactly the
/// grants OPERATIONS.md gives.
pub fn role(admin: process.Name(pog.Message)) -> Nil {
  let db = pog.named_connection(admin)
  let schema = "fence_role"
  install(db, schema)
  list.each(
    [
      "CREATE ROLE fence_app LOGIN",
      "GRANT USAGE ON SCHEMA fence_role TO fence_app",
      "GRANT SELECT ON fence_role.folio_engine_5, fence_role.folio_revision_0, fence_role.folio_erased TO fence_app",
      "GRANT SELECT, INSERT ON fence_role.folio_journal, fence_role.folio_deployment TO fence_app",
      "GRANT SELECT, INSERT, UPDATE ON fence_role.folio_instances, fence_role.folio_formats, fence_role.folio_obligations TO fence_app",
      "GRANT SELECT, INSERT, UPDATE, DELETE ON fence_role.folio_pending TO fence_app",
      "GRANT SELECT ON fence_role.at TO fence_app",
      "GRANT SELECT, INSERT, UPDATE ON fence_role.ticks TO fence_app",
    ],
    releases.execute(db, _),
  )
  let name = connect("fence_app", 4)
  let app = ticks(schema, 0, process.new_subject())
  let assert Ok(s) = runtime.open(app.definition, name)
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(s, "one", app.tick, "twice")
  let assert [again] = timing.ready(s, 1, 2)
  let assert Ok(_) = runtime.deliver(s, again)
  let assert Error(error.Obsolete) = runtime.resume(s, "work:none")
  let assert Error(error.Storage("42501")) =
    runtime.prune_traces(s, duration.milliseconds(1), 10)
  releases.execute(db, "GRANT UPDATE ON fence_role.folio_journal TO fence_app")
  process.sleep(2)
  let assert Ok(2) = runtime.prune_traces(s, duration.milliseconds(1), 10)
  // The grants stay on the renamed view, and the role records the formats.
  move(db, schema, 0, 1)
  let next = ticks(schema, 1, process.new_subject())
  let assert Ok(s) = runtime.open(next.definition, name)
  let assert Ok(#(_, runtime.Accepted(2))) =
    runtime.submit(s, "two", next.tick, "twice")
  // Folio's own tables are still checked, and only they are.
  releases.execute(db, "ALTER TABLE fence_role.ticks ADD COLUMN note text")
  let assert Ok(_) = runtime.open(next.definition, name)
  releases.execute(db, "ALTER TABLE fence_role.folio_pending ADD COLUMN x int")
  let assert Error(error.SchemaChanged) = runtime.open(next.definition, name)
  let assert 1 =
    releases.number(db, "SELECT revision::bigint FROM fence_role.folio_formats")
  io.println(
    "Role: a context installed from its files opened and ran under the application role, before and after a release",
  )
}
