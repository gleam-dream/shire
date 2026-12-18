//// A state machine beside an application's own tables, on Postgres. Its
//// storage can write a table of the application's in the turn's own
//// transaction (`adopting_storage.with_rows`), in the state machine's
//// schema or another of the same database: the row commits with the turn
//// or not at all, under the partition's lock, at one round trip a row.
//// A listener can write such a table in its own turn instead
//// (`adopting_storage.only_rows`): it lags, never disagrees, and holds
//// each fact once. And an application that must keep its own table as
//// the origin records what it still has to send in its own transaction
//// and sends until answered (`adopting_fallback`): everything is sent,
//// each command applied once.

import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import pog
import postgres/adopting_fallback.{type App, App, ToSend}
import postgres/adopting_storage
import rig
import shire.{Applied, Busy, NotWritten, Reaction, Refused, Unavailable, Unknown}
import shire/backend.{type Backend}
import shire/contract.{type Partition}
import shire/memory
import shire/storage.{type Storage, Storage}
import shire/system.{type StateMachine}
import shire_conformance/support/approvals.{Approve}
import shire_conformance/support/codecs
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads
import shire_postgres as postgres

// The rig.

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

fn installed(pool: pog.Connection, about: String) -> postgres.Schema {
  let schema = rig.fresh_schema(about)
  let assert Ok(Nil) = postgres.install(pool, schema)
  schema
}

fn exec(pool: pog.Connection, sql: String) -> Nil {
  let assert Ok(_) = pog.query(sql) |> pog.execute(pool)
  Nil
}

/// A table of the application's, `name` in `schema`, created afresh: one
/// row per approval written, with no key of its own, so an approval
/// written twice shows as two rows.
fn app_table(pool: pog.Connection, schema: String, name: String) -> String {
  exec(pool, "CREATE SCHEMA IF NOT EXISTS \"" <> schema <> "\"")
  let table = "\"" <> schema <> "\"." <> name
  exec(
    pool,
    "CREATE TABLE "
      <> table
      <> " (n bigserial PRIMARY KEY, run text NOT NULL, by text NOT NULL)",
  )
  table
}

fn row(table: String) -> fn(Partition, approvals.Change) -> pog.Query(Nil) {
  fn(partition, change: approvals.Change) {
    pog.query("INSERT INTO " <> table <> " (run, by) VALUES ($1, $2)")
    |> pog.parameter(pog.text(contract.partition_text(partition)))
    |> pog.parameter(pog.text(change.by))
  }
}

fn rows(pool: pog.Connection, table: String) -> List(#(String, String)) {
  let assert Ok(returned) =
    pog.query("SELECT run, by FROM " <> table <> " ORDER BY n")
    |> pog.returning({
      use run <- decode.field(0, decode.string)
      use by <- decode.field(1, decode.string)
      decode.success(#(run, by))
    })
    |> pog.execute(pool)
  returned.rows
}

fn document() -> Storage(approvals.State, approvals.Command, approvals.Change) {
  storage.document(codec: codecs.term(), initial: fn(_) { [] })
}

type Approvals =
  StateMachine(
    approvals.State,
    approvals.Command,
    shire.NoTimer,
    Nil,
    approvals.Refusal,
    Origin,
  )

type World {
  World(system: system.System(Origin), approvals: Approvals)
}

fn backend(
  pool: pog.Connection,
  schema: postgres.Schema,
  listing: List(postgres.Store),
) -> Backend {
  let assert Ok(backend) =
    postgres.backend(
      [postgres.store(contract.name("approvals"), pool, schema), ..listing],
      fn() { t0() },
    )
  backend
}

fn approvals_on(
  backend: Backend,
  storage: Storage(approvals.State, approvals.Command, approvals.Change),
) -> World {
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(approvals.definition(storage))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(approvals) = system.get(started, handle)
  World(system: started, approvals:)
}

fn approve(approvals: Approvals, screen_id: String, run: String, by: String) {
  system.send(
    approvals,
    contract.id(screen_id),
    origin.a_test(),
    Approve(run:, by:),
  )
}

/// What the approvals wrote of `run`: its state, and how many facts of
/// it they announced.
fn written(world: World, run: String) -> #(List(String), Int) {
  let assert Ok(state) = reads.state(world.approvals, contract.partition(run))
  let assert Ok(page) =
    system.facts(
      world.system,
      approvals.approved(),
      after: contract.beginning(),
      at_most: 100,
    )
  #(state, list.count(page.facts, fn(envelope) { { envelope.fact }.0 == run }))
}

/// `inner`, whose save, once it has written, also runs `then` on the
/// turn's connection.
fn and_then(
  inner: Storage(approvals.State, approvals.Command, approvals.Change),
  then: fn(pog.Connection) -> Result(Nil, storage.SaveError),
) -> Storage(approvals.State, approvals.Command, approvals.Change) {
  Storage(..inner, save: fn(turn, changed) {
    use Nil <- result.try(inner.save(turn, changed))
    let assert Ok(conn) = postgres.connection(turn)
    then(conn)
  })
}

// (a) A state machine writes a table of the application's in its turn.

pub fn a_turn_writes_the_applications_row_in_its_own_transaction_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "approvals")
  // In the state machine's own schema, and in another of the database.
  let beside = app_table(pool, postgres.schema_name(schema), "approved")
  let apart = app_table(pool, rig.run_prefix() <> "app_a", "approved")
  list.each([beside, apart], fn(table) {
    let schema = installed(pool, "approvals")
    let world =
      approvals_on(
        backend(pool, schema, []),
        adopting_storage.with_rows(document(), row(table)),
      )
    assert approve(world.approvals, "s1", "r1", "ana") == Applied(Nil)
    assert rows(pool, table) == [#("r1", "ana")]
    assert written(world, "r1") == #(["ana"], 1)
    // A read loads and writes nothing.
    let assert Ok(_) = system.read(world.approvals, contract.partition("r1"))
    assert rows(pool, table) == [#("r1", "ana")]
  })
}

pub fn a_refused_turn_writes_no_row_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "approvals")
  let table = app_table(pool, postgres.schema_name(schema), "approved")
  let world =
    approvals_on(
      backend(pool, schema, []),
      adopting_storage.with_rows(document(), row(table)),
    )
  assert approve(world.approvals, "s1", "r1", "") == Refused(approvals.Nobody)
  assert rows(pool, table) == []
  assert written(world, "r1") == #([], 0)
}

pub fn a_turn_that_fails_after_its_row_writes_no_row_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "approvals")
  let table = app_table(pool, postgres.schema_name(schema), "approved")
  let rows_written = adopting_storage.with_rows(document(), row(table))
  // A crash after the row, a statement that fails after it, and the
  // connection lost after it.
  let failing = [
    #(and_then(rows_written, fn(_) { panic as "the storage crashed" }), pool),
    #(
      and_then(rows_written, fn(conn) {
        pog.query("SELECT 1 / 0")
        |> pog.execute(conn)
        |> result.replace(Nil)
        |> result.map_error(fn(error) {
          storage.SaveFailed(string.inspect(error))
        })
      }),
      pool,
    ),
    #(
      and_then(rows_written, fn(conn) {
        let _ =
          pog.query("SELECT pg_terminate_backend(pg_backend_pid())")
          |> pog.execute(conn)
        Ok(Nil)
      }),
      // A pool of its own: the killed connection stays in it.
      rig.pool(user: "shire", size: 1),
    ),
  ]
  list.each(failing, fn(failing) {
    let #(storage, through) = failing
    let world = approvals_on(backend(through, schema, []), storage)
    let assert NotWritten(_) = approve(world.approvals, "s1", "r1", "ana")
    assert rows(pool, table) == []
  })
  let world = approvals_on(backend(pool, schema, []), rows_written)
  assert written(world, "r1") == #([], 0)
  // The same id, once the storage is sound: applied, once.
  assert approve(world.approvals, "s1", "r1", "ana") == Applied(Nil)
  assert rows(pool, table) == [#("r1", "ana")]
  assert written(world, "r1") == #(["ana"], 1)
}

pub fn a_turn_whose_commit_fails_writes_no_row_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "approvals")
  let name = postgres.schema_name(schema)
  let table = app_table(pool, name, "approved")
  // A rule of the application's checked only at the commit: the run of
  // an approval must be known by then.
  exec(pool, "CREATE TABLE \"" <> name <> "\".runs (run text PRIMARY KEY)")
  exec(
    pool,
    "ALTER TABLE "
      <> table
      <> " ADD FOREIGN KEY (run) REFERENCES \""
      <> name
      <> "\".runs (run) DEFERRABLE INITIALLY DEFERRED",
  )
  let world =
    approvals_on(
      backend(pool, schema, []),
      adopting_storage.with_rows(document(), row(table)),
    )
  assert approve(world.approvals, "s1", "r1", "ana") == NotWritten(Unavailable)
  assert rows(pool, table) == []
  assert written(world, "r1") == #([], 0)
  exec(pool, "INSERT INTO \"" <> name <> "\".runs VALUES ('r1')")
  assert approve(world.approvals, "s1", "r1", "ana") == Applied(Nil)
  assert rows(pool, table) == [#("r1", "ana")]
  assert written(world, "r1") == #(["ana"], 1)
}

pub fn an_approval_sent_again_writes_its_row_once_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "approvals")
  let table = app_table(pool, postgres.schema_name(schema), "approved")
  let world =
    approvals_on(
      backend(pool, schema, []),
      adopting_storage.with_rows(document(), row(table)),
    )
  assert approve(world.approvals, "s1", "r1", "ana") == Applied(Nil)
  assert approve(world.approvals, "s1", "r1", "ana") == Applied(Nil)
  assert approve(world.approvals, "s1", "r1", "ana") == Applied(Nil)
  assert rows(pool, table) == [#("r1", "ana")]
  // Only the id tells them apart: the same approval under another id is
  // another approval.
  assert approve(world.approvals, "s2", "r1", "ana") == Applied(Nil)
  assert rows(pool, table) == [#("r1", "ana"), #("r1", "ana")]
}

/// (b) The commit's reply lost, the state, the fact and the row are all
/// written; the commit lost, none is. Sent again under the same id, it
/// applies once and answers as the first time.
pub fn an_approval_whose_commit_or_reply_is_lost_is_all_or_nothing_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "approvals")
  let table = app_table(pool, postgres.schema_name(schema), "approved")
  let storage = adopting_storage.with_rows(document(), row(table))
  let direct = approvals_on(backend(pool, schema, []), storage)
  let proxied = fn(loss) {
    let #(port, arm) = proxy_start(rig.port())
    let world =
      approvals_on(
        backend(rig.pool_on(port, user: "shire", size: 1), schema, []),
        storage,
      )
    proxy_arm(arm, loss)
    world
  }

  let world = proxied(ReplyLost)
  let assert Unknown(_) = approve(world.approvals, "s1", "r1", "ana")
  assert written(direct, "r1") == #(["ana"], 1)
  assert rows(pool, table) == [#("r1", "ana")]
  assert approve(direct.approvals, "s1", "r1", "ana") == Applied(Nil)
  assert rows(pool, table) == [#("r1", "ana")]

  let world = proxied(CommitLost)
  let assert Unknown(_) = approve(world.approvals, "s2", "r2", "bea")
  assert written(direct, "r2") == #([], 0)
  assert rows(pool, table) == [#("r1", "ana")]
  assert approve(direct.approvals, "s2", "r2", "bea") == Applied(Nil)
  assert approve(direct.approvals, "s2", "r2", "bea") == Applied(Nil)
  assert written(direct, "r2") == #(["bea"], 1)
  assert rows(pool, table) == [#("r1", "ana"), #("r2", "bea")]
}

/// Each row is one statement more in the turn: one round trip, counted by
/// a proxy in front of a pool of one.
pub fn the_applications_row_costs_one_round_trip_test() {
  use pool <- rig.on_postgres()
  let table = app_table(pool, rig.run_prefix() <> "app_trips", "approved")
  let trips = fn(storage) {
    let schema = installed(pool, "approvals")
    let #(port, proxy) = proxy_start(rig.port())
    let world =
      approvals_on(
        backend(rig.pool_on(port, user: "shire", size: 1), schema, []),
        storage,
      )
    assert approve(world.approvals, "s1", "r1", "ana") == Applied(Nil)
    let before = proxy_sent(proxy)
    assert approve(world.approvals, "s2", "r1", "bea") == Applied(Nil)
    proxy_sent(proxy) - before
  }
  let alone = trips(document())
  let with_row = trips(adopting_storage.with_rows(document(), row(table)))
  assert with_row == alone + 1
}

/// The row is written under the partition's lock, held to the commit: a
/// slow write of the application's keeps another turn of the same run
/// waiting, past its budget, and none of another run.
pub fn the_applications_row_is_written_under_the_partitions_lock_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "approvals")
  let table = app_table(pool, postgres.schema_name(schema), "approved")
  let slow = fn(partition, change: approvals.Change) {
    pog.query(
      "INSERT INTO "
      <> table
      <> " (run, by) SELECT $1, $2 FROM (SELECT pg_sleep(0.8)) AS slept",
    )
    |> pog.parameter(pog.text(contract.partition_text(partition)))
    |> pog.parameter(pog.text(change.by))
  }
  let world =
    approvals_on(
      backend(pool, schema, []),
      adopting_storage.with_rows(document(), slow),
    )
  let assert Ok(store) =
    postgres.store(contract.name("approvals"), pool, schema)
    |> postgres.lock_budget(duration.milliseconds(200))
  let assert Ok(impatient) = postgres.backend([store], fn() { t0() })
  let other = approvals_on(impatient, document())
  let done = process.new_subject()
  process.spawn(fn() {
    process.send(done, approve(world.approvals, "s1", "r1", "ana"))
  })
  process.sleep(200)
  assert approve(other.approvals, "s2", "r1", "bea") == NotWritten(Busy)
  assert approve(other.approvals, "s3", "r2", "bea") == Applied(Nil)
  assert process.receive(done, 3000) == Ok(Applied(Nil))
}

// (b) A listener writes the application's table in its own turn.

fn rows_only(table: String) -> Storage(Nil, shire.NoCommand, approvals.Change) {
  adopting_storage.only_rows(row(table))
}

/// The approvals, and a listing that writes the application's table
/// `table` in its turns, on the clock `clock`; `again` starts the same
/// system anew, the listing's store through another pool: another copy,
/// or the same one restarted.
type Listing {
  Listing(
    world: World,
    table: String,
    clock: memory.Clock,
    again: fn(pog.Connection) -> World,
  )
}

fn listed(
  pool: pog.Connection,
  through: pog.Connection,
  keep: fn(String) -> Storage(Nil, shire.NoCommand, approvals.Change),
) -> Listing {
  let schema = installed(pool, "approvals")
  let table = app_table(pool, postgres.schema_name(schema), "listed")
  let clock = memory.clock(at: t0())
  let start = fn(through) {
    let listing =
      shire.state_machine(
        named: contract.name("listing"),
        storage: keep(table),
        evolve: shire.keeps_nothing,
      )
      |> shire.hears(
        [
          shire.on_fact(
            approvals.approved(),
            from: shire.FromBeginning,
            as_heard: fn(heard) {
              let #(run, by) = heard.fact
              [#(contract.partition(run), approvals.Approved(by))]
            },
          ),
        ],
        react: fn(_, _at, approved) { Reaction([approved], []) },
      )
    let #(plan, approvals_handle) =
      system.plan(origins: origin.codec())
      |> system.add(approvals.definition(document()))
    let #(plan, _) = system.add(plan, listing)
    let assert Ok(on) =
      postgres.backend(
        [
          postgres.store(contract.name("approvals"), pool, schema),
          postgres.store(contract.name("listing"), through, schema),
        ],
        fn() { memory.now(clock) },
      )
    let assert Ok(started) =
      system.start_with(
        plan,
        on:,
        options: system.Options(..system.defaults(), pause: duration.seconds(1)),
      )
    let assert Ok(approvals) = system.get(started, approvals_handle)
    World(system: started, approvals:)
  }
  Listing(world: start(through), table:, clock:, again: start)
}

pub fn a_listeners_table_lags_and_holds_each_fact_once_test() {
  use pool <- rig.on_postgres()
  let listing = listed(pool, pool, rows_only)
  let approvals = listing.world.approvals
  assert approve(approvals, "s1", "r1", "ana") == Applied(Nil)
  // Not heard yet: the table lags.
  assert rows(pool, listing.table) == []
  let assert Ok(1) = system.settle(listing.world.system)
  assert rows(pool, listing.table) == [#("r1", "ana")]
  // The same approval again announces nothing new.
  assert approve(approvals, "s1", "r1", "ana") == Applied(Nil)
  let assert Ok(0) = system.settle(listing.world.system)
  // Two copies performing the one delivery: it is taken once.
  assert approve(approvals, "s2", "r1", "bea") == Applied(Nil)
  let other = listing.again(pool)
  let assert Ok([work]) = system.pending(listing.world.system, at_most: 10)
  assert system.perform(listing.world.system, work) == system.Settled
  let _ = system.perform(other.system, work)
  assert rows(pool, listing.table) == [#("r1", "ana"), #("r1", "bea")]
}

pub fn a_listeners_delivery_that_fails_after_its_row_writes_no_row_test() {
  use pool <- rig.on_postgres()
  // The listener's turn fails after its row while the gate is shut.
  let gate = "\"" <> rig.run_prefix() <> "gate\".gate"
  exec(pool, "CREATE SCHEMA \"" <> rig.run_prefix() <> "gate\"")
  exec(pool, "CREATE TABLE " <> gate <> " (shut boolean)")
  exec(pool, "INSERT INTO " <> gate <> " VALUES (true)")
  let failing = fn(table) {
    let inner = rows_only(table)
    Storage(..inner, save: fn(turn, changed) {
      use Nil <- result.try(inner.save(turn, changed))
      let assert Ok(conn) = postgres.connection(turn)
      pog.query("SELECT 1 / (CASE WHEN shut THEN 0 ELSE 1 END) FROM " <> gate)
      |> pog.execute(conn)
      |> result.replace(Nil)
      |> result.map_error(fn(error) {
        storage.SaveFailed(string.inspect(error))
      })
    })
  }
  let listing = listed(pool, pool, failing)
  let system = listing.world.system
  assert approve(listing.world.approvals, "s1", "r1", "ana") == Applied(Nil)
  let assert Ok(_) = system.settle(system)
  assert rows(pool, listing.table) == []
  assert system.pending(system, at_most: 10) == Ok([])
  exec(pool, "UPDATE " <> gate <> " SET shut = false")
  // Tried again once its pause passed.
  memory.advance(listing.clock, by: duration.minutes(10))
  let assert Ok(1) = system.settle(system)
  assert rows(pool, listing.table) == [#("r1", "ana")]
}

pub fn a_listeners_delivery_whose_reply_is_lost_writes_its_row_once_test() {
  use pool <- rig.on_postgres()
  let #(port, arm) = proxy_start(rig.port())
  let listing =
    listed(pool, rig.pool_on(port, user: "shire", size: 1), rows_only)
  assert approve(listing.world.approvals, "s1", "r1", "ana") == Applied(Nil)
  proxy_arm(arm, ReplyLost)
  // The delivery's commit lands, its reply is lost, and the copy's
  // connection with it.
  let _ = system.settle(listing.world.system)
  assert rows(pool, listing.table) == [#("r1", "ana")]
  // Restarted, the copy finds the delivery taken: it writes nothing more.
  let restarted = listing.again(pool)
  memory.advance(listing.clock, by: duration.minutes(10))
  let assert Ok(_) = system.settle(restarted.system)
  assert system.pending(restarted.system, at_most: 10) == Ok([])
  assert rows(pool, listing.table) == [#("r1", "ana")]
}

// (c) The application keeps its own table as the origin.

fn app(pool: pog.Connection) -> App {
  let schema = rig.run_prefix() <> "app_" <> string.inspect(unique())
  exec(pool, "CREATE SCHEMA \"" <> schema <> "\"")
  list.each(["approvals", "to_send"], fn(name) {
    exec(
      pool,
      "CREATE TABLE \""
        <> schema
        <> "\"."
        <> name
        <> " (id text PRIMARY KEY, run text NOT NULL, by text NOT NULL)",
    )
  })
  App(pool:, schema:)
}

fn ids(app: App, name: String) -> List(String) {
  let assert Ok(returned) =
    pog.query(
      "SELECT id FROM \"" <> app.schema <> "\"." <> name <> " ORDER BY id",
    )
    |> pog.returning(decode.field(0, decode.string, decode.success))
    |> pog.execute(app.pool)
  returned.rows
}

pub fn an_approval_and_what_it_still_has_to_send_commit_together_test() {
  use pool <- rig.on_postgres()
  let app = app(pool)
  // What is still to send cannot be written: neither is the approval.
  exec(
    pool,
    "ALTER TABLE \""
      <> app.schema
      <> "\".to_send ADD CHECK (by <> 'unsendable')",
  )
  let assert Error(_) = adopting_fallback.approve(app, "a1", "r1", "unsendable")
  assert ids(app, "approvals") == []
  assert ids(app, "to_send") == []
  let assert Ok(Nil) = adopting_fallback.approve(app, "a2", "r1", "ana")
  assert ids(app, "approvals") == ["a2"]
  assert ids(app, "to_send") == ["a2"]
}

pub fn the_application_sends_everything_once_whatever_crashes_test() {
  use pool <- rig.on_postgres()
  let app = app(pool)
  let schema = installed(pool, "approvals")
  let world = approvals_on(backend(pool, schema, []), document())
  let approvals = world.approvals
  let through = fn(loss) {
    let #(port, arm) = proxy_start(rig.port())
    let world =
      approvals_on(
        backend(rig.pool_on(port, user: "shire", size: 1), schema, []),
        document(),
      )
    proxy_arm(arm, loss)
    world.approvals
  }
  let assert Ok(Nil) = adopting_fallback.approve(app, "a1", "r1", "ana")
  let assert Ok(Nil) = adopting_fallback.approve(app, "a2", "r1", "bea")
  let assert Ok(Nil) = adopting_fallback.approve(app, "a3", "r2", "cid")
  let assert Ok(Nil) = adopting_fallback.approve(app, "a4", "r2", "dan")
  let assert Ok(Nil) = adopting_fallback.approve(app, "a5", "r3", "eve")
  // a1: the application crashed after its commit, before any send.
  // a2: sent and applied; the application crashed before marking it.
  assert adopting_fallback.send(approvals, ToSend("a2", "r1", "bea"))
  // a3: the store failed before anything was written.
  assert !adopting_fallback.send(through(RowGarbled), ToSend("a3", "r2", "cid"))
  // a4: the commit's reply was lost: applied, not known.
  assert !adopting_fallback.send(through(ReplyLost), ToSend("a4", "r2", "dan"))
  // a5: the commit was lost: not applied, not known.
  assert !adopting_fallback.send(through(CommitLost), ToSend("a5", "r3", "eve"))
  assert ids(app, "to_send") == ["a1", "a2", "a3", "a4", "a5"]
  // A pass whose store loses the first commit, a1's: a1 is not known to
  // be applied, and stays to send. (The pool connects again, so what the
  // pass sends after may be answered, and is marked.)
  adopting_fallback.send_pending(app, through(CommitLost))
  assert list.contains(ids(app, "to_send"), "a1")
  // After the restart, one pass sends what is still to send.
  adopting_fallback.send_pending(app, approvals)
  assert ids(app, "to_send") == []
  assert reads.state(approvals, contract.partition("r1")) == Ok(["bea", "ana"])
  assert reads.state(approvals, contract.partition("r2")) == Ok(["dan", "cid"])
  assert reads.state(approvals, contract.partition("r3")) == Ok(["eve"])
  // Another pass sends nothing more.
  adopting_fallback.send_pending(app, approvals)
  assert reads.state(approvals, contract.partition("r1")) == Ok(["bea", "ana"])
}

// The proxy (see `postgres_test_ffi`).

type Proxy

type Loss {
  ReplyLost
  CommitLost
  RowGarbled
}

@external(erlang, "postgres_test_ffi", "proxy_start")
fn proxy_start(target: Int) -> #(Int, Proxy)

@external(erlang, "postgres_test_ffi", "proxy_arm")
fn proxy_arm(proxy: Proxy, loss: Loss) -> Nil

@external(erlang, "postgres_test_ffi", "proxy_sent")
fn proxy_sent(proxy: Proxy) -> Int

@external(erlang, "postgres_test_ffi", "unique")
fn unique() -> Int
