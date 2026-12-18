//// Upgrading a store's tables in place. Every published version of the
//// tables is recorded under `test/postgres/versions/` and never changes;
//// a store at any recorded version is upgraded to what a fresh install
//// makes; and a step applies once, whole or not at all, whatever crashes
//// and however many copies upgrade at once, keeping the work the store
//// holds. There is no step yet past the first version a deployed store
//// can hold, so the steps these tests apply are their own.

import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import pog
import rig
import shire
import shire/backend
import shire/contract
import shire/memory
import shire/storage
import shire/system
import shire/work
import shire_conformance/flow/app.{Issued}
import shire_conformance/flow/state
import shire_conformance/support/codecs
import shire_conformance/support/ledger
import shire_conformance/support/origin
import shire_conformance/support/tabs
import shire_postgres as postgres

/// Where the published versions are recorded, one file each.
const recorded = "test/postgres/versions"

/// The schema the recorded versions are written for.
fn recorded_schema() -> postgres.Schema {
  let assert Ok(schema) = postgres.schema("recorded_schema")
  schema
}

// Without a database.

/// Each version `migrations` lists is recorded as published, and no
/// published version changes: a change of the tables is a new step,
/// never an edit of a version a store may hold. A version not yet
/// recorded fails this test; `SHIRE_RECORD_VERSIONS=1 gleam test` records
/// it, and never writes over a recorded one.
pub fn every_published_version_is_recorded_and_never_changes_test() {
  let migrations = postgres.migrations(recorded_schema())
  let versions = list.map(migrations, fn(migration) { migration.version })
  // Numbered from the first version a deployed store can hold, one apart.
  assert versions == int_range(13, 12 + list.length(migrations))
  list.each(migrations, fn(migration) {
    let path = recorded <> "/" <> int.to_string(migration.version) <> ".sql"
    case read_file(path), getenv("SHIRE_RECORD_VERSIONS") {
      Ok(text), _ -> {
        let changed =
          "version "
          <> int.to_string(migration.version)
          <> " differs from its record in "
          <> path
          <> ": a published version never changes; add a step instead"
        assert text == migration.sql as changed
      }
      Error(Nil), Ok(_) -> write_file(path, migration.sql)
      Error(Nil), Error(Nil) ->
        panic as "a version is not recorded: run SHIRE_RECORD_VERSIONS=1 gleam test"
    }
  })
  assert recorded_versions() == versions
}

// Upgraded equals fresh.

/// A store at each recorded version, made from its recorded text, is
/// upgraded by `install` to exactly what a fresh install makes: the same
/// tables, columns, types, defaults, indexes, constraints, sequences and
/// grants, at the same version.
pub fn every_recorded_version_upgrades_to_a_fresh_install_test() {
  use pool <- rig.on_postgres()
  let fresh = rig.fresh_schema("fresh")
  let assert Ok(Nil) = postgres.install(pool, fresh)
  list.each(recorded_versions(), fn(version) {
    let schema = rig.fresh_schema("from" <> int.to_string(version))
    recorded_at(pool, schema, version)
    assert version_of(pool, schema) == Ok(version)
    let assert Ok(Nil) = postgres.install(pool, schema)
    assert version_of(pool, schema) == version_of(pool, fresh)
    assert catalog(pool, schema) == catalog(pool, fresh)
  })
}

/// With a step of its own, a store at the first version is upgraded to
/// exactly what a fresh install at the next one makes; and the comparison
/// sees a step that forgets part of what a fresh install makes.
pub fn a_step_upgrades_to_what_a_fresh_install_makes_test() {
  use pool <- rig.on_postgres()
  let upgraded = rig.fresh_schema("upgraded")
  let assert Ok(Nil) = postgres.install(pool, upgraded)
  let assert Ok(Nil) =
    postgres.install_from(pool, upgraded, with_step(upgraded, adding))
  assert version_of(pool, upgraded) == Ok(14)
  let fresh = rig.fresh_schema("fresh")
  let assert Ok(Nil) =
    postgres.install_from(pool, fresh, with_step(fresh, adding))
  assert catalog(pool, upgraded) == catalog(pool, fresh)
  // A store upgraded by a step that leaves out the index differs.
  let forgetful = rig.fresh_schema("forgetful")
  let assert Ok(Nil) = postgres.install(pool, forgetful)
  let assert Ok(Nil) =
    postgres.install_from(
      pool,
      forgetful,
      with_step(forgetful, fn(schema) { list.take(adding(schema), 1) }),
    )
  assert catalog(pool, forgetful) != catalog(pool, fresh)
}

// Refusals.

/// Tables newer than the code knows are never installed over, and a start
/// refuses them: a release rolled back never writes into them.
pub fn a_store_newer_than_the_code_is_refused_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let assert Ok(Nil) =
    postgres.install_from(pool, schema, with_step(schema, adding))
  let before = catalog(pool, schema)
  assert postgres.install(pool, schema)
    == Error(postgres.NewerThanKnown(found: 14, known: 13))
  assert start_tabs(pool, schema)
    == Error([system.NotInstalled(contract.name("tabs"), 13, Some(14))])
  assert catalog(pool, schema) == before
  assert version_of(pool, schema) == Ok(14)
}

/// Tables at a version older than the first a deployed store can hold have
/// no step: `install` says so and changes nothing.
pub fn a_store_older_than_the_first_version_has_no_step_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let assert Ok(1) =
    exec(pool, "UPDATE " <> t(schema, "shire_version") <> " SET version = 5")
  let before = catalog(pool, schema)
  assert postgres.install(pool, schema)
    == Error(postgres.OlderThanKnown(found: 5, oldest: 13))
  assert catalog(pool, schema) == before
  assert version_of(pool, schema) == Ok(5)
  assert start_tabs(pool, schema)
    == Error([system.NotInstalled(contract.name("tabs"), 13, Some(5))])
}

/// Tables of the library with no version recorded, as an install applied
/// in part by hand would leave them, are refused, never installed over.
pub fn a_half_installed_store_is_refused_test() {
  use pool <- rig.on_postgres()
  // The first statements of the first version, and nothing more.
  let partly = rig.fresh_schema("partly")
  let assert Ok(_) =
    exec(pool, "CREATE SCHEMA \"" <> postgres.schema_name(partly) <> "\"")
  let assert [first, ..] = postgres.migrations(partly)
  let assert [one, two, ..] = string.split(first.sql, ";\n")
  let assert Ok(_) = exec(pool, one)
  let assert Ok(_) = exec(pool, two)
  let assert Error(postgres.HalfInstalled(found:)) =
    postgres.install(pool, partly)
  assert found != []
  assert !list.contains(found, "shire_version")
  assert start_tabs(pool, partly)
    == Error([system.NotInstalled(contract.name("tabs"), 13, None)])
  // The version's row deleted.
  let emptied = rig.fresh_schema("emptied")
  let assert Ok(Nil) = postgres.install(pool, emptied)
  let assert Ok(1) = exec(pool, "DELETE FROM " <> t(emptied, "shire_version"))
  let before = catalog(pool, emptied)
  let assert Error(postgres.HalfInstalled(found:)) =
    postgres.install(pool, emptied)
  assert list.contains(found, "shire_version")
  assert catalog(pool, emptied) == before
  // The version's table dropped.
  let dropped = rig.fresh_schema("dropped")
  let assert Ok(Nil) = postgres.install(pool, dropped)
  let assert Ok(_) = exec(pool, "DROP TABLE " <> t(dropped, "shire_version"))
  let assert Error(postgres.HalfInstalled(found:)) =
    postgres.install(pool, dropped)
  assert list.contains(found, "shire_outbox")
}

// A step applies once, whole or not at all.

/// A step whose statement fails leaves the tables and their version as
/// they were; applied again once fixed, it upgrades them.
pub fn a_step_that_fails_changes_nothing_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let before = catalog(pool, schema)
  let assert Error(postgres.InstallFailed(_)) =
    postgres.install_from(
      pool,
      schema,
      with_step(schema, fn(schema) {
        list.append(adding(schema), ["SELECT 1 / 0"])
      }),
    )
  assert version_of(pool, schema) == Ok(13)
  assert catalog(pool, schema) == before
  let assert Ok(Nil) =
    postgres.install_from(pool, schema, with_step(schema, adding))
  assert version_of(pool, schema) == Ok(14)
}

/// A step cut off between its statements, its connection gone, leaves the
/// tables and their version as they were.
pub fn a_step_cut_off_between_its_statements_changes_nothing_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let before = catalog(pool, schema)
  // A pool of its own: the connection it loses stays dead in it.
  let lonely = rig.pool(user: "shire", size: 1)
  let assert Error(postgres.InstallFailed(_)) =
    postgres.install_from(
      lonely,
      schema,
      with_step(schema, fn(schema) {
        let assert [column, index] = adding(schema)
        [column, "SELECT pg_terminate_backend(pg_backend_pid())", index]
      }),
    )
  assert version_of(pool, schema) == Ok(13)
  assert catalog(pool, schema) == before
  let assert Ok(Nil) =
    postgres.install_from(pool, schema, with_step(schema, adding))
  assert version_of(pool, schema) == Ok(14)
}

/// Copies that install and upgrade one schema at once each succeed, and
/// each version is applied once: a step applied twice would fail, and
/// counts itself.
pub fn copies_upgrading_at_once_apply_each_step_once_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let counted = fn(schema) {
    list.append(adding(schema), [
      "CREATE TABLE " <> t(schema, "shire_test_applied") <> " (at integer)",
      "INSERT INTO " <> t(schema, "shire_test_applied") <> " VALUES (1)",
    ])
  }
  let installs =
    at_once(8, fn() {
      postgres.install_from(pool, schema, with_step(schema, counted))
    })
  assert installs == list.repeat(Ok(Nil), 8)
  assert version_of(pool, schema) == Ok(14)
  assert count(pool, "SELECT count(*) FROM " <> t(schema, "shire_test_applied"))
    == 1
}

/// A step applied by a migration tool to tables at another version than
/// the one it upgrades, as when applied twice, is refused whole.
pub fn a_step_applied_to_another_version_is_refused_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let versions = with_step(schema, adding)
  let assert Ok(Nil) = postgres.install_from(pool, schema, versions)
  let before = catalog(pool, schema)
  let assert [_, step] = versions
  let assert Error(pog.TransactionRolledBack(pog.PostgresqlError(message:, ..))) =
    pog.transaction(pool, fn(conn) {
      string.split(step.sql, ";\n")
      |> list.filter(fn(statement) { string.trim(statement) != "" })
      |> list.try_each(fn(statement) { exec(conn, statement) })
    })
  assert message
    == "shire: this step upgrades tables at version 13, and they are at 14"
  assert version_of(pool, schema) == Ok(14)
  assert catalog(pool, schema) == before
}

// A copy at another version than its tables.

/// What a copy is told of tables at version `found` when it reads and
/// writes version `knows`.
fn refused(found found: Int, knows knows: Int) -> String {
  "the tables are at version "
  <> int.to_string(found)
  <> ", and this copy reads and writes version "
  <> int.to_string(knows)
}

/// Every write of a copy of the release before, still running when a step
/// upgraded its tables, and of a newer release, on tables not yet
/// upgraded, is refused and writes nothing: a turn, whatever it was
/// entered for (a command, a delivery, a firing, a call's result); the
/// bookkeeping of the work it walks, takes, tries and lets go; a person's
/// acts; a call begun.
pub fn a_copy_at_another_version_writes_nothing_test() {
  use pool <- rig.on_postgres()
  let older = rig.fresh_schema("older")
  let assert Ok(Nil) = postgres.install(pool, older)
  let held = holding(pool, older)
  let assert Ok(Nil) =
    postgres.install_from(pool, older, with_step(older, every_row_anew))
  every_write_refused(pool, older, held, knows: 13, found: 14)
  let newer = rig.fresh_schema("newer")
  let assert Ok(Nil) = postgres.install(pool, newer)
  let held = holding(pool, newer)
  every_write_refused(pool, newer, held, knows: 14, found: 13)
}

/// What `holding` left in a store: a call and a timer, each of them taken
/// by the copy "old", and the call parked for a person.
type Held {
  Held(call: work.LineId, timer: work.TimerId)
}

fn machine() -> contract.Name {
  contract.name("tabs")
}

fn t0() {
  timestamp.from_unix_seconds(1_700_000_000)
}

/// A turn's ending that records `id` and writes `lines` and `timers`.
fn committing(
  id: String,
  lines: List(backend.Message),
  timers: List(backend.TimerChange),
) -> backend.Ending {
  let id = contract.id(id)
  backend.Commit(
    record: backend.Decided(
      id:,
      command: "a command",
      outcome: backend.WasApplied(""),
      source: backend.Direct("a test"),
      at: t0(),
    ),
    lines: list.map(lines, backend.Line(id, _)),
    timers:,
    owes: None,
    settled: [],
  )
}

/// Work of every kind in `schema`, by a copy at the tables' version: a
/// turn that writes a call and arms a timer, both taken by the copy "old",
/// and the call parked.
fn holding(pool: pog.Connection, schema: postgres.Schema) -> Held {
  let assert Ok(b) =
    postgres.backend([postgres.store(machine(), pool, schema)], t0)
  let p = contract.partition("p")
  let assert Ok(_) =
    b.turn(
      machine(),
      p,
      backend.Entry(contract.id("made"), backend.Unguarded),
      fn(_) {
        #(
          committing("made", [backend.Call(outside: "outside", body: "b")], [
            backend.Arm("alarm", due: t0()),
          ]),
          dynamic.nil(),
        )
      },
    )
  let call = work.LineId(machine(), p, 1)
  let timer = work.TimerId(machine(), p, "alarm", 1)
  let claim = backend.Claim("old", t0(), timestamp.add(t0(), duration.hours(1)))
  let assert Ok([_, _]) =
    b.claim(machine(), [work.Call(call), work.Fire(timer)], claim)
  let assert Ok(Nil) =
    b.keep_track(
      work.Call(call),
      work.Track(
        ..work.untried,
        status: work.Parked(work.SetAside("a test parks it"), t0()),
      ),
    )
  Held(call:, timer:)
}

/// Every write of a copy that reads and writes version `knows` on the
/// tables of `schema`, at version `found`, refused, and the tables as they
/// were.
fn every_write_refused(
  pool: pog.Connection,
  schema: postgres.Schema,
  held: Held,
  knows knows: Int,
  found found: Int,
) -> Nil {
  let assert Ok(b) =
    postgres.backend(
      [postgres.knowing(postgres.store(machine(), pool, schema), knows)],
      t0,
    )
  let before = rows(pool, schema)
  let reason = refused(found:, knows:)
  let p = contract.partition("p")
  let line = held.call
  list.each(
    [
      backend.Unguarded,
      backend.Delivering(line:, now: t0()),
      backend.Hearing(line:, now: t0()),
      backend.Firing(timer: held.timer, now: t0()),
      backend.Storing(held.call),
    ],
    fn(guard) {
      assert b.turn(
          machine(),
          p,
          backend.Entry(contract.id("again"), guard),
          fn(_) {
            #(
              committing("again", [], [backend.Arm("other", t0())]),
              dynamic.nil(),
            )
          },
        )
        == Error(backend.Unanswered(reason))
    },
  )
  let call = work.Call(held.call)
  let skipped =
    work.Track(..work.untried, status: work.Skipped("ana", "a test", t0()))
  let owed =
    backend.Owed(
      partition: p,
      line: backend.Line(
        contract.id("skip"),
        backend.Answer(
          ask: held.call,
          came: contract.PassedOver("ana", "a test"),
        ),
      ),
      chain: work.Chain(work.Root(machine(), p, contract.id("made")), 1),
      at: t0(),
    )
  let claim = backend.Claim("old", t0(), timestamp.add(t0(), duration.hours(1)))
  assert b.keep_track(call, work.untried) == down(reason)
  assert b.unpark(call, work.untried) == down(reason)
  assert b.pass_over(call, skipped, None) == down(reason)
  assert b.pass_over(call, skipped, Some(owed)) == down(reason)
  assert b.claim(machine(), [call, work.Fire(held.timer)], claim)
    == down(reason)
  assert b.note(
      machine(),
      [
        backend.Walked(
          backend.Reading(machine(), machine(), []),
          [],
          backend.start,
          False,
        ),
      ],
      claim,
    )
    == down(reason)
  assert b.starts(machine(), [#(machine(), "kind", backend.start)])
    == down(reason)
  assert b.advance(machine(), held.call) == down(reason)
  assert b.begin_call(machine(), held.call, claim) == down(reason)
  assert b.release(machine(), "old") == down(reason)
  assert rows(pool, schema) == before
}

/// The failure of a store that refused, for `reason`.
fn down(reason: String) -> Result(a, backend.Failure) {
  Error(backend.StoreDown(reason))
}

/// Every row of every table of `schema`, as text, in order.
fn rows(pool: pog.Connection, schema: postgres.Schema) -> List(String) {
  list.map(["shire_version", ..tables()], fn(table) {
    let assert Ok(pog.Returned(rows: [text], ..)) =
      pog.query(
        "SELECT '"
        <> table
        <> ": ' || coalesce(string_agg(r::text, ' | ' ORDER BY r::text), '') FROM "
        <> t(schema, table)
        <> " r",
      )
      |> pog.returning(decode.field(0, decode.string, decode.success))
      |> pog.execute(pool)
    text
  })
}

// A step and the copies writing meanwhile.

/// A turn in flight when a step begins holds the step back until it
/// commits: what it wrote, in the format before, is then upgraded by the
/// step with everything else.
pub fn a_turn_in_flight_holds_a_step_back_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let assert Ok(b) =
    postgres.backend([postgres.store(machine(), pool, schema)], t0)
  let inside = process.new_subject()
  let turned = process.new_subject()
  process.spawn(fn() {
    let go = process.new_subject()
    process.send(
      turned,
      b.turn(
        machine(),
        contract.partition("p"),
        backend.Entry(contract.id("in-flight"), backend.Unguarded),
        fn(_) {
          // Paused after its first statement, before it writes.
          process.send(inside, go)
          let assert Ok(Nil) = process.receive(go, 10_000)
          #(committing("in-flight", [], []), dynamic.nil())
        },
      ),
    )
  })
  let assert Ok(go) = process.receive(inside, 5000)
  let stepped = process.new_subject()
  process.spawn(fn() {
    process.send(
      stepped,
      postgres.install_from(pool, schema, with_step(schema, marking)),
    )
  })
  // The step waits for the turn.
  until_waiting(pool, version_lock(schema))
  assert process.receive(stepped, 100) == Error(Nil)
  process.send(go, Nil)
  let assert Ok(Ok(_)) = process.receive(turned, 5000)
  assert process.receive(stepped, 5000) == Ok(Ok(Nil))
  assert commands(pool, schema) == ["v14:a command"]
}

/// A turn that begins while a step runs waits for it, and then, seeing
/// the tables upgraded, is refused and writes nothing; so is a write
/// outside a turn.
pub fn a_turn_during_a_step_waits_and_is_refused_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let assert Ok(b) =
    postgres.backend([postgres.store(machine(), pool, schema)], t0)
  let p = contract.partition("p")
  let assert Ok(_) =
    b.turn(
      machine(),
      p,
      backend.Entry(contract.id("before"), backend.Unguarded),
      fn(_) {
        #(
          committing("before", [backend.Call("outside", "b")], []),
          dynamic.nil(),
        )
      },
    )
  // The step pauses after its own statements, before it records its
  // version, on a lock the test holds.
  let release = process.new_subject()
  let locked = process.new_subject()
  process.spawn(fn() {
    let _ =
      pog.transaction(pool, fn(conn) {
        let assert Ok(_) =
          exec(
            conn,
            "SELECT 1 FROM (SELECT pg_advisory_xact_lock(4242)) AS held",
          )
        let go = process.new_subject()
        process.send(locked, go)
        let assert Ok(Nil) = process.receive(go, 10_000)
        Ok(Nil)
      })
    process.send(release, Nil)
  })
  let assert Ok(go) = process.receive(locked, 5000)
  let stepped = process.new_subject()
  process.spawn(fn() {
    process.send(
      stepped,
      postgres.install_from(
        pool,
        schema,
        with_step(schema, fn(schema) {
          list.append(marking(schema), [
            "SELECT 1 FROM (SELECT pg_advisory_xact_lock(4242)) AS held",
          ])
        }),
      ),
    )
  })
  until_waiting(pool, "locktype = 'advisory' AND objid = 4242")
  let turned = process.new_subject()
  process.spawn(fn() {
    process.send(
      turned,
      b.turn(
        machine(),
        p,
        backend.Entry(contract.id("during"), backend.Unguarded),
        fn(_) { #(committing("during", [], []), dynamic.nil()) },
      ),
    )
  })
  let released = process.new_subject()
  process.spawn(fn() { process.send(released, b.release(machine(), "old")) })
  // Both wait for the step.
  until_waiting_count(pool, version_lock(schema), 2)
  assert process.receive(turned, 100) == Error(Nil)
  process.send(go, Nil)
  let assert Ok(Nil) = process.receive(release, 5000)
  assert process.receive(stepped, 5000) == Ok(Ok(Nil))
  let reason = refused(found: 14, knows: 13)
  assert process.receive(turned, 5000) == Ok(Error(backend.Unanswered(reason)))
  assert process.receive(released, 5000) == Ok(Error(backend.StoreDown(reason)))
  assert commands(pool, schema) == ["v14:a command"]
}

/// A step of the tests that writes every record's command anew, as a step
/// that changes the format of a column would: `v14:` before it.
fn marking(schema: postgres.Schema) -> List(String) {
  [
    "UPDATE "
    <> t(schema, "shire_records")
    <> " SET command = 'v14:' || command WHERE command IS NOT NULL",
  ]
}

/// The commands recorded in `schema`, in order.
fn commands(pool: pog.Connection, schema: postgres.Schema) -> List(String) {
  let assert Ok(returned) =
    pog.query(
      "SELECT command FROM "
      <> t(schema, "shire_records")
      <> " ORDER BY command",
    )
    |> pog.returning(decode.field(0, decode.string, decode.success))
    |> pog.execute(pool)
  returned.rows
}

/// The condition on `pg_locks` of a wait for the version of `schema`.
fn version_lock(schema: postgres.Schema) -> String {
  "relation = '" <> t(schema, "shire_version") <> "'::regclass"
}

/// Wait until a lock `condition` says is waited for.
fn until_waiting(pool: pog.Connection, condition: String) -> Nil {
  until_waiting_count(pool, condition, 1)
}

/// Wait until `waiting` requests of locks `condition` says are waited for.
fn until_waiting_count(
  pool: pog.Connection,
  condition: String,
  waiting: Int,
) -> Nil {
  waited(pool, condition, waiting, 500)
}

fn waited(pool: pog.Connection, condition: String, waiting: Int, tries: Int) {
  let found =
    count(
      pool,
      "SELECT count(*) FROM pg_locks WHERE NOT granted AND " <> condition,
    )
  case found >= waiting, tries {
    True, _ -> Nil
    False, 0 -> panic as "the lock was never waited for"
    False, _ -> {
      process.sleep(10)
      waited(pool, condition, waiting, tries - 1)
    }
  }
}

// Work survives an upgrade.

/// The reference flow, its work in flight (lines not yet delivered, asks
/// owed, timers armed, calls not made), one delivery parked for a person,
/// and the work offered taken by its copy, which still runs when its
/// stores are upgraded by a step that adds a column to every table and
/// writes every row anew. From then on that copy writes nothing: what it
/// sends, delivers, fires, calls, takes or lets go, and a person's retry
/// or skip through it, are refused. The release before refuses to start
/// on the tables; the new one, once the old copy's claims lapse, finishes
/// every order, each number used once, each charge posted once, the
/// reconciliation clean.
pub fn work_in_flight_survives_an_upgrade_test() {
  use pool <- rig.on_postgres()
  let schemas =
    list.map(app.names(), fn(name) {
      let schema = rig.fresh_schema(contract.name_text(name))
      let assert Ok(Nil) = postgres.install(pool, schema)
      #(name, schema)
    })
  let stores = fn(knowing) {
    list.map(schemas, fn(pair) { knowing(postgres.store(pair.0, pool, pair.1)) })
  }
  let tag = "app" <> int.to_string(state.unique())
  let clock = memory.clock(at: app.t0())
  let assert Ok(before) =
    postgres.backend(stores(fn(store) { store }), fn() { memory.now(clock) })
  let #(plan, handles) = app.plan(rig.postgres(), tag, True)
  let s = app.start(tag, rig.postgres(), clock, before, plan, handles)
  app.limited(s, 100)
  assert app.open(s, "i1", "cu", 10) == shire.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.open(s, "i2", "cu", 10) == shire.Owed
  assert app.open(s, "i3", "cu", 20) == shire.Owed
  assert app.open(s, "i4", "cu", 30) == shire.Owed
  until_all_in_flight(s, pool, schemas, 200)
  // The copy takes the work offered, and parks a delivery for a person.
  let assert Ok(taken) = system.pending(s.system, at_most: 100)
  let assert Ok(parked) =
    list.find(taken, fn(one) {
      case one {
        work.Deliver(..) -> True
        _ -> False
      }
    })
  let assert Ok(Nil) =
    before.keep_track(
      parked,
      work.Track(
        ..work.untried,
        status: work.Parked(work.SetAside("a test parks it"), memory.now(clock)),
      ),
    )
  let taken = list.filter(taken, fn(one) { one != parked })
  assert list.any(taken, fn(one) {
    case one {
      work.Call(..) -> True
      _ -> False
    }
  })
  // The stores are upgraded while the copy still runs.
  list.each(schemas, fn(pair) {
    let assert Ok(Nil) =
      postgres.install_from(pool, pair.1, with_step(pair.1, every_row_anew))
  })
  let upgraded = list.map(schemas, fn(pair) { rows(pool, pair.1) })
  // From then on the old copy writes nothing.
  let refusal = system.StoreError(refused(found: 14, knows: 13))
  list.each([armed(pool, schemas), ..taken], fn(one) {
    assert system.perform(s.system, one) == system.StoreFailed(refusal)
  })
  assert app.open(s, "i5", "cu", 5) == shire.NotWritten(shire.Unavailable)
  assert system.pending(s.system, at_most: 100) == Error(refusal)
  assert system.retry(s.system, parked) == Error(system.Unrecorded(refusal))
  assert system.skip(s.system, parked, by: "ana", because: "a test")
    == Error(system.Unrecorded(refusal))
  assert system.release(s.system) == Error(refusal)
  assert list.map(schemas, fn(pair) { rows(pool, pair.1) }) == upgraded
  let assert Error(problems) =
    app.try_start(tag, rig.postgres(), clock, before, plan, handles)
  assert problems
    == list.map(schemas, fn(pair) { system.NotInstalled(pair.0, 13, Some(14)) })
  // The new release replaces it, and takes its work once its claims
  // lapse; a person retries the parked delivery.
  let assert Ok(after) =
    postgres.backend(stores(postgres.knowing(_, 14)), fn() { memory.now(clock) })
  let s = app.on(s, after)
  memory.advance(clock, app.options().claim)
  let assert Ok(Nil) = system.retry(s.system, parked)
  app.settle(s)
  app.wait(s, duration.minutes(app.hold_minutes + 1))
  let numbers =
    list.map(["i1", "i2", "i3", "i4"], fn(id) {
      let assert Issued(number) = app.act(s, id)
      number
    })
  assert list.sort(numbers, int.compare) == [1, 2, 3, 4]
  assert app.posted(s, "cu") == 70
  app.clean(s)
}

/// The firing of a timer armed in one of `schemas`.
fn armed(
  pool: pog.Connection,
  schemas: List(#(contract.Name, postgres.Schema)),
) -> work.Work {
  let assert Ok(timer) =
    list.find_map(schemas, fn(pair) {
      let assert Ok(returned) =
        pog.query(
          "SELECT partition, signal, generation FROM "
          <> t(pair.1, "shire_timers")
          <> " WHERE status = 'armed' ORDER BY partition, signal LIMIT 1",
        )
        |> pog.returning({
          use partition <- decode.field(0, decode.string)
          use signal <- decode.field(1, decode.string)
          use generation <- decode.field(2, decode.int)
          decode.success(work.TimerId(
            pair.0,
            contract.partition(partition),
            signal,
            generation,
          ))
        })
        |> pog.execute(pool)
      list.first(returned.rows)
    })
  work.Fire(timer)
}

/// Perform the flow's work one piece at a time until a line waits to be
/// delivered, an answer is owed, a timer is armed and a call waits, all
/// at once.
fn until_all_in_flight(
  s: app.App,
  pool: pog.Connection,
  schemas: List(#(contract.Name, postgres.Schema)),
  tries: Int,
) -> Nil {
  let assert Ok(pending) = system.pending(s.system, at_most: 100)
  let waiting = fn(table, condition) {
    list.fold(schemas, 0, fn(sum, pair) {
      sum
      + count(
        pool,
        "SELECT count(*) FROM " <> t(pair.1, table) <> " WHERE " <> condition,
      )
    })
  }
  let in_flight =
    list.any(pending, fn(one) {
      case one {
        work.Deliver(..) -> True
        _ -> False
      }
    })
    && waiting("shire_owed", "true") > 0
    && waiting("shire_timers", "status = 'armed'") > 0
    && waiting("shire_calls", "begun IS NULL") > 0
  let assert Ok(Nil) = system.release(s.system)
  case in_flight, pending, tries {
    True, _, _ -> Nil
    False, [], _ -> panic as "the work ended before it was all in flight"
    False, _, 0 -> panic as "the work was never all in flight at once"
    False, [first, ..], _ -> {
      let _ = system.perform(s.system, first)
      until_all_in_flight(s, pool, schemas, tries - 1)
    }
  }
}

// Steps of the tests.

/// The migrations of `schema`, with one more step from version 13 to 14
/// made of `statements`.
fn with_step(
  schema: postgres.Schema,
  statements: fn(postgres.Schema) -> List(String),
) -> List(postgres.Migration) {
  list.append(postgres.migrations(schema), [
    postgres.step(
      schema,
      from: 13,
      name: "a step of the tests",
      statements: statements(schema),
    ),
  ])
}

/// A column on the outbox, and an index of it.
fn adding(schema: postgres.Schema) -> List(String) {
  [
    "ALTER TABLE " <> t(schema, "shire_outbox") <> " ADD COLUMN note text",
    "CREATE INDEX shire_outbox_note ON "
      <> t(schema, "shire_outbox")
      <> " (state_machine, note)",
  ]
}

/// A column added to every table, and every row written anew with it.
fn every_row_anew(schema: postgres.Schema) -> List(String) {
  list.flat_map(tables(), fn(table) {
    [
      "ALTER TABLE " <> t(schema, table) <> " ADD COLUMN upgraded boolean",
      "UPDATE " <> t(schema, table) <> " SET upgraded = true",
    ]
  })
}

fn tables() -> List(String) {
  [
    "shire_partitions", "shire_records", "shire_outbox", "shire_timers",
    "shire_places", "shire_marks", "shire_edges", "shire_tracks",
    "shire_documents", "shire_calls", "shire_owed",
  ]
}

// The store.

fn t(schema: postgres.Schema, table: String) -> String {
  "\"" <> postgres.schema_name(schema) <> "\"." <> table
}

fn exec(pool: pog.Connection, sql: String) -> Result(Int, pog.QueryError) {
  pog.query(sql)
  |> pog.execute(pool)
  |> result.map(fn(returned) { returned.count })
}

fn count(pool: pog.Connection, sql: String) -> Int {
  let assert Ok(pog.Returned(rows: [n], ..)) =
    pog.query(sql)
    |> pog.returning(decode.field(0, decode.int, decode.success))
    |> pog.execute(pool)
  n
}

fn version_of(
  pool: pog.Connection,
  schema: postgres.Schema,
) -> Result(Int, Nil) {
  pog.query("SELECT version FROM " <> t(schema, "shire_version"))
  |> pog.returning(decode.field(0, decode.int, decode.success))
  |> pog.execute(pool)
  |> result.replace_error(Nil)
  |> result.try(fn(returned) { list.first(returned.rows) })
}

/// Whether the tabs, with the ledger they tell, start on `schema`.
fn start_tabs(
  pool: pog.Connection,
  schema: postgres.Schema,
) -> Result(Nil, List(system.Problem)) {
  let ledger_schema = rig.fresh_schema("ledger")
  let assert Ok(Nil) = postgres.install(pool, ledger_schema)
  let assert Ok(backend) =
    postgres.backend(
      [
        postgres.store(contract.name("ledger"), pool, ledger_schema),
        postgres.store(contract.name("tabs"), pool, schema),
      ],
      postgres.wall_clock,
    )
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> ledger.joins(storage_document(fn(_) { [] }))
    |> system.add(tabs.definition(
      "tabs",
      storage_document(fn(_) { tabs.initial() }),
    ))
  system.start(plan, on: backend) |> result.replace(Nil)
}

fn storage_document(initial) {
  storage.document(codec: codecs.term(), initial:)
}

/// The tables of `schema` as each recorded version up to `version` made
/// them, each applied in one transaction, as a migration tool would.
fn recorded_at(pool: pog.Connection, schema: postgres.Schema, version: Int) {
  let name = postgres.schema_name(schema)
  let assert Ok(_) = exec(pool, "CREATE SCHEMA \"" <> name <> "\"")
  list.each(int_range(13, version), fn(each) {
    let assert Ok(text) =
      read_file(recorded <> "/" <> int.to_string(each) <> ".sql")
    let assert Ok(Nil) =
      pog.transaction(pool, fn(conn) {
        string.replace(text, "recorded_schema", name)
        |> string.split(";\n")
        |> list.filter(fn(statement) { string.trim(statement) != "" })
        |> list.try_each(fn(statement) { exec(conn, statement) })
      })
  })
}

/// What the catalog says of `schema`: its relations and their grants, its
/// tables' columns in order with their types, nullability, defaults and
/// grants, its indexes, constraints and sequences; the schema's name
/// written as `S`.
fn catalog(pool: pog.Connection, schema: postgres.Schema) -> List(String) {
  let name = postgres.schema_name(schema)
  let assert Ok(returned) =
    pog.query(
      "SELECT item FROM (
  SELECT 'relation ' || c.relname || ' ' || c.relkind::text || ' '
    || coalesce(c.relacl::text, '') AS item
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = $1
  UNION ALL
  SELECT 'column ' || c.relname || ' '
    || (row_number() OVER (PARTITION BY c.oid ORDER BY a.attnum))::text
    || ' ' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod)
    || CASE WHEN a.attnotnull THEN ' not null' ELSE '' END
    || coalesce(' default ' || pg_get_expr(d.adbin, d.adrelid), '')
    || coalesce(' ' || a.attacl::text, '')
  FROM pg_attribute a
  JOIN pg_class c ON c.oid = a.attrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
  WHERE n.nspname = $1 AND c.relkind IN ('r', 'p') AND a.attnum > 0
    AND NOT a.attisdropped
  UNION ALL
  SELECT 'index ' || pg_get_indexdef(i.indexrelid)
  FROM pg_index i
  JOIN pg_class c ON c.oid = i.indrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = $1
  UNION ALL
  SELECT 'constraint ' || c.relname || ' ' || k.conname || ' '
    || pg_get_constraintdef(k.oid)
  FROM pg_constraint k
  JOIN pg_class c ON c.oid = k.conrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = $1
  UNION ALL
  SELECT 'sequence ' || c.relname || ' ' || s.seqtypid::regtype::text || ' '
    || s.seqstart || ' ' || s.seqincrement || ' ' || s.seqmin || ' '
    || s.seqmax || ' ' || s.seqcache || ' ' || s.seqcycle::text
  FROM pg_sequence s
  JOIN pg_class c ON c.oid = s.seqrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = $1
) AS items ORDER BY item",
    )
    |> pog.parameter(pog.text(name))
    |> pog.returning(decode.field(0, decode.string, decode.success))
    |> pog.execute(pool)
  list.map(returned.rows, string.replace(_, name, "S"))
}

// Helpers.

/// `body` run in `copies` processes at once, and what each returned.
fn at_once(copies: Int, body: fn() -> a) -> List(a) {
  let done = process.new_subject()
  list.each(int_range(1, copies), fn(_) {
    process.spawn(fn() { process.send(done, body()) })
  })
  list.map(int_range(1, copies), fn(_) {
    let assert Ok(answer) = process.receive(done, 30_000)
    answer
  })
}

fn int_range(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..int_range(from + 1, to)]
  }
}

/// The versions recorded, in order.
fn recorded_versions() -> List(Int) {
  list_dir(recorded)
  |> list.filter_map(fn(file) {
    case string.split(file, ".") {
      [number, "sql"] -> int.parse(number)
      _ -> Error(Nil)
    }
  })
  |> list.sort(int.compare)
}

@external(erlang, "postgres_test_ffi", "read_file")
fn read_file(path: String) -> Result(String, Nil)

@external(erlang, "postgres_test_ffi", "write_file")
fn write_file(path: String, text: String) -> Nil

@external(erlang, "postgres_test_ffi", "list_dir")
fn list_dir(path: String) -> List(String)

@external(erlang, "postgres_test_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)
