//// What only the Postgres backend can show: schema names, installing the
//// tables, the partition's lock and its budget, statement errors and lost
//// connections inside a turn, a commit whose reply is lost, and that one
//// state machine's role cannot touch another state machine's tables. Each test
//// that needs the database runs only when the test database runs.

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
import shire.{Applied, Busy, CommitUnanswered, NotWritten, Unavailable, Unknown}
import shire/backend.{type Backend}
import shire/contract
import shire/memory
import shire/storage.{type Storage, LoadFailed, SaveFailed, Storage}
import shire/system.{type StateMachine}
import shire/work
import shire_conformance/support/codecs
import shire_conformance/support/ledger
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/picky
import shire_conformance/support/reads
import shire_conformance/support/tabs.{
  type Change, type Command, type Refusal, type Tab, type Timer, Tab,
}
import shire_postgres as postgres

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

/// A backend of `stores`, and of the ledger the tabs tell, installed
/// afresh through `pool`.
fn on(pool: pog.Connection, stores: List(postgres.Store)) -> Backend {
  let ledger =
    postgres.store(contract.name("ledger"), pool, installed(pool, "ledger"))
  let assert Ok(backend) = postgres.backend([ledger, ..stores], fn() { t0() })
  backend
}

/// `plan` with the ledger the tabs tell.
fn with_ledger(plan: system.Plan(Origin)) -> system.Plan(Origin) {
  ledger.joins(
    plan,
    storage.document(codec: codecs.term(), initial: fn(_) { [] }),
  )
}

fn installed(pool: pog.Connection, about: String) -> postgres.Schema {
  let schema = rig.fresh_schema(about)
  let assert Ok(Nil) = postgres.install(pool, schema)
  schema
}

fn exec(pool: pog.Connection, sql: String) -> Result(Int, pog.QueryError) {
  pog.query(sql)
  |> pog.execute(pool)
  |> result.map(fn(returned) { returned.count })
}

fn document() -> Storage(Tab, Command, Change) {
  storage.document(codec: codecs.term(), initial: fn(_) { tabs.initial() })
}

fn tabs_on(
  backend: Backend,
  storage: Storage(Tab, Command, Change),
) -> StateMachine(Tab, Command, Timer, Nil, Refusal, Origin) {
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> with_ledger
    |> system.add(tabs.definition("tabs", storage))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, handle)
  tabs
}

fn store(pool: pog.Connection, schema: postgres.Schema) -> postgres.Store {
  postgres.store(contract.name("tabs"), pool, schema)
}

fn snapshot(backend: Backend, partition: String) {
  let assert Ok(snapshot) =
    postgres.snapshot(
      of: backend,
      state_machine: contract.name("tabs"),
      partition: contract.partition(partition),
    )
  snapshot
}

fn id(text: String) -> contract.Id {
  contract.id(text)
}

fn t1() -> contract.Partition {
  contract.partition("t1")
}

// Without a database.

pub fn a_schema_name_is_a_plain_lowercase_identifier_test() {
  let assert Ok(schema) = postgres.schema("orders_2")
  assert postgres.schema_name(schema) == "orders_2"
  let assert Ok(_) = postgres.schema("_private")
  let assert Ok(_) = postgres.schema(string.repeat("a", 63))
  list.each(
    [
      "",
      "Orders",
      "2orders",
      "a-b",
      "a b",
      "a\"b",
      "a;drop",
      "pg_catalog",
      "é",
      string.repeat("a", 64),
    ],
    fn(name) {
      assert postgres.schema(name) == Error(postgres.NotAnIdentifier(name))
    },
  )
}

pub fn a_lock_budget_stays_below_the_pools_checkout_limit_test() {
  let pool = pog.named_connection(process.new_name("nowhere"))
  let assert Ok(schema) = postgres.schema("tabs")
  let one = store(pool, schema)
  let assert Ok(_) = postgres.lock_budget(one, duration.milliseconds(1))
  let assert Ok(_) = postgres.lock_budget(one, duration.seconds(4))
  list.each(
    [duration.seconds(0), duration.milliseconds(4001), duration.seconds(5)],
    fn(budget) {
      assert postgres.lock_budget(one, budget)
        == Error(postgres.BudgetOutOfRange(budget))
    },
  )
}

pub fn a_backend_takes_one_store_per_state_machine_test() {
  let pool = pog.named_connection(process.new_name("nowhere"))
  let assert Ok(a) = postgres.schema("a")
  let assert Ok(b) = postgres.schema("b")
  assert postgres.backend([store(pool, a), store(pool, b)], fn() { t0() })
    |> result.map(fn(_) { Nil })
    == Error(postgres.StoreGivenTwice(contract.name("tabs")))
}

pub fn the_connection_is_only_a_postgres_turns_test() {
  let assert Ok(on) = postgres.backend([], fn() { t0() })
  let turn = backend.storage_turn(on:, partition: t1(), native: dynamic.nil())
  assert postgres.connection(turn) == Error(postgres.NotPostgres)
  let assert Error(LoadFailed(_)) = document().load(turn, storage.Whole)
  let assert Error(SaveFailed(_)) =
    document().save(
      turn,
      storage.Changed(tabs.initial(), [tabs.Opened], tabs.Tab(True, 0)),
    )
}

// Installing.

pub fn a_state_machine_whose_tables_are_not_installed_does_not_start_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> with_ledger
    |> system.add(tabs.definition("tabs", document()))
  let backend = on(pool, [store(pool, schema)])
  assert system.start(plan, on: backend)
    |> result.map(fn(_) { Nil })
    == Error([system.NotInstalled(contract.name("tabs"), 13, None)])
  let assert Ok(Nil) = postgres.install(pool, schema)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, handle)
  assert system.send(tabs, id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  // Installing again changes nothing.
  let assert Ok(Nil) = postgres.install(pool, schema)
  assert reads.state(tabs, t1()) == Ok(Tab(open: True, total: 0))
  // Tables of another version: not installed, and not installed over.
  let assert Ok(1) =
    exec(
      pool,
      "UPDATE \""
        <> postgres.schema_name(schema)
        <> "\".shire_version SET version = 99",
    )
  assert system.start(plan, on: backend)
    |> result.map(fn(_) { Nil })
    == Error([system.NotInstalled(contract.name("tabs"), 13, Some(99))])
  assert postgres.install(pool, schema)
    == Error(postgres.NewerThanKnown(found: 99, known: 13))
}

pub fn tables_of_an_earlier_version_have_no_step_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> with_ledger
    |> system.add(tabs.definition("tabs", document()))
  let backend = on(pool, [store(pool, schema)])
  // Installed, then marked as an earlier release left them.
  let assert Ok(Nil) = postgres.install(pool, schema)
  let assert Ok(1) =
    exec(
      pool,
      "UPDATE \""
        <> postgres.schema_name(schema)
        <> "\".shire_version SET version = 5",
    )
  assert system.start(plan, on: backend)
    |> result.map(fn(_) { Nil })
    == Error([system.NotInstalled(contract.name("tabs"), 13, Some(5))])
  // No step from it: installing over it fails and changes nothing.
  let assert Error(postgres.InstallFailed(_)) = postgres.install(pool, schema)
  assert system.start(plan, on: backend)
    |> result.map(fn(_) { Nil })
    == Error([system.NotInstalled(contract.name("tabs"), 13, Some(5))])
}

/// Apply the migrations' SQL as an application's migration tool would, in
/// one transaction.
fn migrate(
  pool: pog.Connection,
  schema: postgres.Schema,
) -> Result(Nil, pog.TransactionError(pog.QueryError)) {
  pog.transaction(pool, fn(conn) {
    postgres.migrations(schema)
    |> list.flat_map(fn(migration) { string.split(migration.sql, ";\n") })
    |> list.filter(fn(statement) { string.trim(statement) != "" })
    |> list.try_each(fn(statement) { exec(conn, statement) })
  })
}

pub fn migrations_applied_twice_are_refused_and_change_nothing_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  assert list.map(postgres.migrations(schema), fn(migration) {
      #(migration.version, migration.name)
    })
    == [#(13, "shire tables")]
  let assert Ok(_) =
    exec(pool, "CREATE SCHEMA \"" <> postgres.schema_name(schema) <> "\"")
  let assert Ok(Nil) = migrate(pool, schema)
  let tabs = tabs_on(on(pool, [store(pool, schema)]), document())
  assert system.send(tabs, id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  // Its tables exist: the second application is refused as a whole.
  let assert Error(pog.TransactionRolledBack(pog.PostgresqlError(
    code: "42P07",
    ..,
  ))) = migrate(pool, schema)
  assert reads.state(tabs, t1()) == Ok(Tab(open: True, total: 0))
  assert system.send(tabs, id("c2"), origin.a_test(), tabs.Add("t1", 2))
    == Applied(Nil)
}

// The lock.

pub fn a_lock_held_past_the_budget_answers_busy_and_writes_nothing_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "tabs")
  let assert Ok(budgeted) =
    postgres.lock_budget(store(pool, schema), duration.milliseconds(200))
  let backend = on(pool, [budgeted])
  let tabs = tabs_on(backend, document())
  assert system.send(tabs, id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  let before = snapshot(backend, "t1")
  // Another session holds the partition's row lock until told.
  let held = process.new_subject()
  process.spawn(fn() {
    let release = process.new_subject()
    let _ =
      pog.transaction(pool, fn(conn) {
        let assert Ok(_) =
          exec(
            conn,
            "SELECT 1 FROM \""
              <> postgres.schema_name(schema)
              <> "\".shire_partitions WHERE partition = 't1' FOR UPDATE",
          )
        process.send(held, release)
        let _ = process.receive(release, 4000)
        Ok(Nil)
      })
    process.send(held, release)
  })
  let assert Ok(release) = process.receive(held, 2000)
  let started = monotonic_ms()
  assert system.send(tabs, id("c2"), origin.a_test(), tabs.Add("t1", 5))
    == NotWritten(Busy)
  let waited = monotonic_ms() - started
  assert waited >= 200 && waited < 1000
  assert snapshot(backend, "t1") == before
  process.send(release, Nil)
  let assert Ok(_) = process.receive(held, 2000)
  // Once it is free, the same command applies.
  assert system.send(tabs, id("c2"), origin.a_test(), tabs.Add("t1", 5))
    == Applied(Nil)
  assert reads.state(tabs, t1()) == Ok(Tab(open: True, total: 5))
}

/// A counter of the row versions written to the schema's
/// `shire_partitions` and committed: a trigger adds one for each row
/// inserted or updated.
fn counting_versions(
  pool: pog.Connection,
  schema: postgres.Schema,
) -> fn() -> Int {
  let s = "\"" <> postgres.schema_name(schema) <> "\""
  list.each(
    [
      "CREATE TABLE " <> s <> ".versions (n bigint NOT NULL)",
      "INSERT INTO " <> s <> ".versions VALUES (0)",
      "CREATE FUNCTION "
        <> s
        <> ".count_version() RETURNS trigger LANGUAGE plpgsql AS
$$BEGIN UPDATE "
        <> s
        <> ".versions SET n = n + 1; RETURN NULL; END$$",
      "CREATE TRIGGER counted AFTER INSERT OR UPDATE ON "
        <> s
        <> ".shire_partitions FOR EACH ROW EXECUTE FUNCTION "
        <> s
        <> ".count_version()",
    ],
    fn(statement) {
      let assert Ok(_) = exec(pool, statement)
    },
  )
  fn() {
    let assert Ok(pog.Returned(rows: [n], ..)) =
      pog.query("SELECT n FROM " <> s <> ".versions")
      |> pog.returning(decode.field(0, decode.int, decode.success))
      |> pog.execute(pool)
    n
  }
}

/// The lines of the tabs in `schema`, as partition and number.
fn numbered(
  pool: pog.Connection,
  schema: postgres.Schema,
) -> List(#(String, Int)) {
  let assert Ok(pog.Returned(rows:, ..)) =
    pog.query(
      "SELECT partition, seq FROM \""
      <> postgres.schema_name(schema)
      <> "\".shire_outbox WHERE state_machine = 'tabs' ORDER BY partition, seq",
    )
    |> pog.returning({
      use partition <- decode.field(0, decode.string)
      use seq <- decode.field(1, decode.int)
      decode.success(#(partition, seq))
    })
    |> pog.execute(pool)
  rows
}

pub fn a_turn_writes_its_partitions_row_once_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "tabs")
  let versions = counting_versions(pool, schema)
  let tabs = tabs_on(on(pool, [store(pool, schema)]), document())
  // A partition's first turn creates its row, and its commit writes it.
  assert system.send(tabs, id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert versions() == 2
  // Each later turn only writes it at its commit: taking the lock writes
  // no version of the row.
  assert system.send(tabs, id("c2"), origin.a_test(), tabs.Add("t1", 5))
    == Applied(Nil)
  assert versions() == 3
  assert system.send(tabs, id("c3"), origin.a_test(), tabs.Add("t1", 1))
    == Applied(Nil)
  assert versions() == 4
}

/// First turns of brand-new partitions, several at once on each: every
/// one applies, one at a time, and each partition's lines are numbered
/// with no gap and no number twice.
pub fn first_turns_of_a_new_partition_at_once_take_turns_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "tabs")
  let tabs = tabs_on(on(pool, [store(pool, schema)]), document())
  let names = list.map(int_range(1, 20), fn(n) { "n" <> int.to_string(n) })
  let senders = int_range(1, 4)
  let done = process.new_subject()
  list.each(senders, fn(sender) {
    process.spawn(fn() {
      list.each(names, fn(name) {
        let command = tabs.Copy(name, "ledger", "x")
        let key = id(name <> "-" <> int.to_string(sender))
        process.send(
          done,
          until_taken(fn() { system.send(tabs, key, origin.a_test(), command) }),
        )
      })
    })
  })
  list.each(senders, fn(_) {
    list.each(names, fn(_) {
      assert process.receive(done, 10_000) == Ok(Applied(Nil))
    })
  })
  assert numbered(pool, schema)
    == list.flat_map(names |> list.sort(string.compare), fn(name) {
      list.map(senders, fn(seq) { #(name, seq) })
    })
}

/// Send until the lock is taken: a turn that waited past the budget
/// answers Busy and wrote nothing.
fn until_taken(send: fn() -> shire.Answer(a, b)) -> shire.Answer(a, b) {
  case send() {
    NotWritten(Busy) -> until_taken(send)
    answer -> answer
  }
}

/// A turn whose partition another session creates while the turn waits
/// for it takes the lock once that session commits, and numbers its
/// lines after the ones that session wrote.
pub fn a_turn_waiting_on_a_partition_being_created_numbers_after_it_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "tabs")
  let tabs = tabs_on(on(pool, [store(pool, schema)]), document())
  let release =
    holding(
      pool,
      [
        "INSERT INTO \""
        <> postgres.schema_name(schema)
        <> "\".shire_partitions (state_machine, partition, written, turns)
         VALUES ('tabs', 'n1', 3, 1)",
      ],
      process.new_subject(),
    )
  let answered = process.new_subject()
  process.spawn(fn() {
    process.send(
      answered,
      system.send(
        tabs,
        id("c1"),
        origin.a_test(),
        tabs.Copy("n1", "ledger", "x"),
      ),
    )
  })
  process.sleep(300)
  assert process.receive(answered, 0) == Error(Nil)
  process.send(release, Nil)
  assert process.receive(answered, 3000) == Ok(Applied(Nil))
  assert numbered(pool, schema) == [#("n1", 4)]
}

/// A partition another session is creating, held past the budget: the
/// turn answers Busy, as for a row that exists.
pub fn a_partition_being_created_past_the_budget_answers_busy_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "tabs")
  let assert Ok(budgeted) =
    postgres.lock_budget(store(pool, schema), duration.milliseconds(200))
  let tabs = tabs_on(on(pool, [budgeted]), document())
  let done = process.new_subject()
  let release =
    holding(
      pool,
      [
        "INSERT INTO \""
        <> postgres.schema_name(schema)
        <> "\".shire_partitions (state_machine, partition, written)
         VALUES ('tabs', 'n1', 0)",
      ],
      done,
    )
  let started = monotonic_ms()
  assert system.send(tabs, id("c1"), origin.a_test(), tabs.Open("n1"))
    == NotWritten(Busy)
  let waited = monotonic_ms() - started
  assert waited >= 200 && waited < 1000
  process.send(release, Nil)
  let assert Ok(_) = process.receive(done, 2000)
  assert system.send(tabs, id("c1"), origin.a_test(), tabs.Open("n1"))
    == Applied(Nil)
}

/// A partition's first turn that rolls back leaves no row for it.
pub fn a_first_turn_rolled_back_leaves_no_partition_row_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "tabs")
  let failing =
    Storage(..document(), save: fn(_, _) { Error(SaveFailed("refused")) })
  let tabs = tabs_on(on(pool, [store(pool, schema)]), failing)
  let assert NotWritten(_) =
    system.send(tabs, id("c1"), origin.a_test(), tabs.Open("n1"))
  let assert Ok(rows) =
    exec(
      pool,
      "SELECT 1 FROM \""
        <> postgres.schema_name(schema)
        <> "\".shire_partitions WHERE partition = 'n1'",
    )
  assert rows == 0
}

// The scan mark.

/// A reader's scan mark in a source, as its store holds it.
fn mark_of(
  pool: pog.Connection,
  schema: postgres.Schema,
  source: String,
) -> List(#(Int, String, Int)) {
  let assert Ok(pog.Returned(rows:, ..)) =
    pog.query(
      "SELECT tx, partition, seq FROM \""
      <> postgres.schema_name(schema)
      <> "\".shire_marks WHERE source = $1",
    )
    |> pog.parameter(pog.text(source))
    |> pog.returning({
      use tx <- decode.field(0, decode.int)
      use partition <- decode.field(1, decode.string)
      use seq <- decode.field(2, decode.int)
      decode.success(#(tx, partition, seq))
    })
    |> pog.execute(pool)
  rows
}

/// The tabs and the ledger that reads them, on `pool`, with the ledger's
/// schema: what a test of the ledger's mark in the tabs needs.
fn tabs_and_ledger(
  pool: pog.Connection,
) -> #(
  system.System(Origin),
  StateMachine(Tab, Command, Timer, Nil, Refusal, Origin),
  postgres.Schema,
) {
  let ledger_schema = installed(pool, "ledger")
  let assert Ok(backend) =
    postgres.backend(
      [
        postgres.store(contract.name("ledger"), pool, ledger_schema),
        store(pool, installed(pool, "tabs")),
      ],
      fn() { t0() },
    )
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> with_ledger
    |> system.add(tabs.definition("tabs", document()))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, handle)
  #(started, tabs, ledger_schema)
}

/// Run `statements` in a transaction of another session, and hold it open
/// until the subject returned is sent `Nil` (or 4 seconds pass); `done`
/// hears when it ended.
fn holding(
  pool: pog.Connection,
  statements: List(String),
  done: process.Subject(process.Subject(Nil)),
) -> process.Subject(Nil) {
  process.spawn(fn() {
    let release = process.new_subject()
    let _ =
      pog.transaction(pool, fn(conn) {
        list.each(statements, fn(statement) {
          let assert Ok(_) = exec(conn, statement)
        })
        process.send(done, release)
        let _ = process.receive(release, 4000)
        Ok(Nil)
      })
    process.send(done, release)
  })
  let assert Ok(release) = process.receive(done, 2000)
  release
}

/// A copy that finds a reader's mark held by another copy skips writing
/// it and goes on: `pending` still offers the new work, its turn runs,
/// and nothing waits on the mark. The next take writes it.
pub fn a_mark_another_copy_holds_is_skipped_and_never_waited_for_test() {
  use pool <- rig.on_postgres()
  let #(started, tabs, ledger_schema) = tabs_and_ledger(pool)
  assert system.send(tabs, id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert system.send(tabs, id("c2"), origin.a_test(), tabs.Add("t1", 1))
    == Applied(Nil)
  // A first take writes the ledger's mark in the tabs.
  let assert Ok([first]) = system.pending(started, at_most: 100)
  assert system.perform(started, first) == system.Settled
  let assert [before] = mark_of(pool, ledger_schema, "tabs")
  assert system.send(tabs, id("c3"), origin.a_test(), tabs.Add("t1", 2))
    == Applied(Nil)
  // Another copy holds the mark's row.
  let done = process.new_subject()
  let release =
    holding(
      pool,
      [
        "SELECT 1 FROM \""
        <> postgres.schema_name(ledger_schema)
        <> "\".shire_marks WHERE source = 'tabs' FOR UPDATE",
      ],
      done,
    )
  let began = monotonic_ms()
  let assert Ok([second]) = system.pending(started, at_most: 100)
  assert system.perform(started, second) == system.Settled
  let waited = monotonic_ms() - began
  assert waited < 500
  // The mark was not written; the work was found all the same.
  assert mark_of(pool, ledger_schema, "tabs") == [before]
  assert reads.state(tabs, t1()) == Ok(Tab(open: True, total: 3))
  process.send(release, Nil)
  let assert Ok(_) = process.receive(done, 2000)
  // Free again: the next take walks from the mark it left and moves it.
  assert system.pending(started, at_most: 100) == Ok([])
  let assert [after] = mark_of(pool, ledger_schema, "tabs")
  assert after.0 > before.0
}

/// The same while another copy is writing a reader's first mark in a
/// source, as a copy does: under the mark's advisory lock, its row
/// inserted and not yet committed.
pub fn a_first_mark_another_copy_is_writing_is_never_waited_for_test() {
  use pool <- rig.on_postgres()
  let #(started, tabs, ledger_schema) = tabs_and_ledger(pool)
  assert system.send(tabs, id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert system.send(tabs, id("c2"), origin.a_test(), tabs.Add("t1", 1))
    == Applied(Nil)
  let marks = "\"" <> postgres.schema_name(ledger_schema) <> "\".shire_marks"
  let done = process.new_subject()
  let release =
    holding(
      pool,
      [
        "SELECT 1 FROM (SELECT pg_advisory_xact_lock(hashtext('"
          <> marks
          <> "'), hashtext('6:ledgertabs'))) AS locked",
        "INSERT INTO " <> marks <> " VALUES ('ledger', 'tabs', 0, '', 0)",
      ],
      done,
    )
  let began = monotonic_ms()
  let assert Ok([work]) = system.pending(started, at_most: 100)
  assert system.perform(started, work) == system.Settled
  assert monotonic_ms() - began < 500
  process.send(release, Nil)
  let assert Ok(_) = process.receive(done, 2000)
  // The other copy's mark stands; the next take moves it past the line.
  assert mark_of(pool, ledger_schema, "tabs") == [#(0, "", 0)]
  assert system.pending(started, at_most: 100) == Ok([])
  let assert [#(tx, _, _)] = mark_of(pool, ledger_schema, "tabs")
  assert tx > 0
}

// Errors and lost connections inside a turn.

/// A document storage whose save, once an addition is among the changes,
/// runs `statement` on the turn's connection after writing the state; and
/// either reports its error or, with `swallow`, hides it.
fn running(statement: String, swallow: Bool) -> Storage(Tab, Command, Change) {
  let inner = document()
  Storage(..inner, save: fn(turn, changed: storage.Changed(Tab, Change)) {
    let assert Ok(Nil) = inner.save(turn, changed)
    let adds =
      list.any(changed.changes, fn(change) {
        case change {
          tabs.Added(_) -> True
          _ -> False
        }
      })
    case adds {
      False -> Ok(Nil)
      True -> {
        let assert Ok(conn) = postgres.connection(turn)
        case exec(conn, statement), swallow {
          Ok(_), _ | Error(_), True -> Ok(Nil)
          Error(error), False -> Error(SaveFailed(string.inspect(error)))
        }
      }
    }
  })
}

pub fn a_statement_error_in_the_storage_aborts_the_whole_turn_test() {
  use pool <- rig.on_postgres()
  list.each([True, False], fn(swallow) {
    let schema = installed(pool, "tabs")
    let backend = on(pool, [store(pool, schema)])
    let tabs = tabs_on(backend, running("SELECT 1 / 0", swallow))
    assert system.send(tabs, id("c1"), origin.a_test(), tabs.Open("t1"))
      == Applied(Nil)
    let before = snapshot(backend, "t1")
    // The addition would write a record, a tell, a fact and a timer: an
    // error its storage hid still aborts all of them.
    assert system.send(tabs, id("c2"), origin.a_test(), tabs.Add("t1", 5))
      == NotWritten(Unavailable)
    assert snapshot(backend, "t1") == before
    assert reads.state(tabs, t1()) == Ok(Tab(open: True, total: 0))
  })
}

pub fn a_connection_killed_in_a_turn_writes_nothing_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "tabs")
  // A pool of its own: the killed connection stays in it (see below).
  let doomed = rig.pool(user: "shire", size: 1)
  let backend = on(pool, [store(doomed, schema)])
  let tabs =
    tabs_on(
      backend,
      running("SELECT pg_terminate_backend(pg_backend_pid())", True),
    )
  assert system.send(tabs, id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  let watch = on(pool, [store(pool, schema)])
  let before = snapshot(watch, "t1")
  assert system.send(tabs, id("c2"), origin.a_test(), tabs.Add("t1", 5))
    == NotWritten(Unavailable)
  assert snapshot(watch, "t1") == before
  let watched = tabs_on(watch, document())
  assert reads.state(watched, t1()) == Ok(Tab(open: True, total: 0))
}

pub fn a_store_that_cannot_be_reached_writes_nothing_and_says_so_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "tabs")
  let backend = on(pool, [store(rig.dead_pool(), schema)])
  // The state machine's tables cannot even be checked.
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", document()))
  let assert Error([system.StoreUnavailable(state_machine: _, reason: _)]) =
    system.start(plan, on: backend)
    |> result.map(fn(_) { Nil })
  // A turn cannot begin: certainly not written.
  assert backend.turn(
      contract.name("tabs"),
      t1(),
      backend.Entry(contract.id("c"), backend.Unguarded),
      fn(_) { #(backend.Rollback, dynamic.nil()) },
    )
    |> result.map(fn(_) { Nil })
    |> result.map_error(fn(failure) {
      case failure {
        backend.Unanswered(_) -> "store down"
        _ -> "other"
      }
    })
    == Error("store down")
}

/// A known limitation of pgo 0.20, not of this library: pgo does not
/// notice that the server closed an idle pooled connection. Observed here,
/// on a pool of one, after the server ends its connection: the
/// connection's process crashes on the late `tcp_closed` and is restarted,
/// and the pool keeps the dead connection beside the new one for good. Of
/// five queries in a row 100 ms apart, the 1st, 3rd and 5th fail with
/// `QueryTimeout` (pog's reading of a closed socket), at once, and the 2nd
/// and 4th succeed; queries back to back within a millisecond all meet the
/// dead one after the first success. This test records that at least one
/// query fails; if it starts failing, pgo was fixed.
pub fn pgo_keeps_a_connection_the_server_closed_test() {
  use pool <- rig.on_postgres()
  let lonely = rig.pool(user: "shire", size: 1)
  let assert Ok(pog.Returned(rows: [pid], ..)) =
    pog.query("SELECT pg_backend_pid()")
    |> pog.returning(pog_int())
    |> pog.execute(lonely)
  let assert Ok(_) =
    pog.query("SELECT pg_terminate_backend($1)")
    |> pog.parameter(pog.int(pid))
    |> pog.execute(pool)
  process.sleep(300)
  let tries =
    list.map(list.repeat(Nil, 5), fn(_) {
      let tried = exec(lonely, "SELECT 1")
      process.sleep(100)
      case tried {
        Ok(_) -> "ok"
        Error(error) -> string.inspect(error)
      }
    })
  rig.say(
    "\n  pgo 0.20, 5 queries after the server closed the pool's connection: "
    <> string.inspect(tries),
  )
  assert list.any(tries, fn(tried) { tried != "ok" })
}

/// The cure for the limitation above, inside the backend: a turn whose
/// connection turns out closed at BEGIN or at its lock, before anything
/// of it reached the database, is tried again on another checkout. On a
/// store whose one pooled connection the server closed while idle, every
/// send applies.
pub fn a_store_whose_idle_connection_the_server_closed_heals_test() {
  use pool <- rig.on_postgres()
  let lonely = rig.pool(user: "shire", size: 1)
  let schema = installed(pool, "healing")
  let ledger =
    postgres.store(contract.name("ledger"), lonely, installed(pool, "ledger"))
  let assert Ok(backend) =
    postgres.backend(
      [ledger, postgres.store(contract.name("tabs"), lonely, schema)],
      fn() { t0() },
    )
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> with_ledger
    |> system.add(tabs.definition("tabs", document()))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, handle)
  assert system.send(tabs, id("c0"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  let assert Ok(pog.Returned(rows: [pid], ..)) =
    pog.query("SELECT pg_backend_pid()")
    |> pog.returning(pog_int())
    |> pog.execute(lonely)
  let assert Ok(_) =
    pog.query("SELECT pg_terminate_backend($1)")
    |> pog.parameter(pog.int(pid))
    |> pog.execute(pool)
  process.sleep(300)
  let answers =
    list.map(int_range(1, 5), fn(n) {
      let sent =
        system.send(
          tabs,
          id("c" <> int.to_string(n)),
          origin.a_test(),
          tabs.Add("t1", n),
        )
      process.sleep(100)
      sent
    })
  assert answers == list.repeat(Applied(Nil), 5)
}

/// The same cure for reads: every read outside a turn gets its connection
/// the way a turn does, and is tried once more when the connection turned
/// out closed. On a store whose one pooled connection the server closed
/// while idle, every read answers, back to back.
pub fn reads_on_a_connection_the_server_closed_heal_test() {
  use pool <- rig.on_postgres()
  let lonely = rig.pool(user: "shire", size: 1)
  let assert Ok(backend) =
    postgres.backend(
      [
        postgres.store(
          contract.name("ledger"),
          lonely,
          installed(pool, "ledger"),
        ),
        postgres.store(contract.name("tabs"), lonely, installed(pool, "tabs")),
      ],
      fn() { t0() },
    )
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> with_ledger
    |> system.add(tabs.definition("tabs", document()))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, handle)
  assert system.send(tabs, id("c0"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert system.send(tabs, id("c1"), origin.a_test(), tabs.Add("t1", 1))
    == Applied(Nil)
  let assert Ok(pog.Returned(rows: [pid], ..)) =
    pog.query("SELECT pg_backend_pid()")
    |> pog.returning(pog_int())
    |> pog.execute(lonely)
  let assert Ok(_) =
    pog.query("SELECT pg_terminate_backend($1)")
    |> pog.parameter(pog.int(pid))
    |> pog.execute(pool)
  process.sleep(300)
  let reads = [
    #("read", fn() { reads.state(tabs, t1()) |> result.replace(Nil) |> ok }),
    #("armed", fn() { reads.armed(tabs, t1()) |> result.replace(Nil) |> ok }),
    #("watch", fn() { system.watch(started) |> result.replace(Nil) |> ok }),
    #("parked", fn() { system.parked(started) |> result.replace(Nil) |> ok }),
    #("next_wake", fn() {
      system.next_wake(started) |> result.replace(Nil) |> ok
    }),
    #("pending", fn() {
      system.pending(started, at_most: 100) |> result.replace(Nil) |> ok
    }),
  ]
  // Back to back, twice over: the pool keeps the closed connection.
  let reads = list.append(reads, reads)
  let answers = list.map(reads, fn(read) { #(read.0, { read.1 }()) })
  assert answers == list.map(reads, fn(read) { #(read.0, Ok(Nil)) })
}

fn ok(answer: Result(Nil, e)) -> Result(Nil, String) {
  result.map_error(answer, string.inspect)
}

fn int_range(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..int_range(from + 1, to)]
  }
}

fn pog_int() {
  use value <- decode.field(0, decode.int)
  decode.success(value)
}

// Reading a store's contents grows with its lines, not with its lines
// times its partitions: reconciliation reads every state machine's contents.

pub fn contents_of_many_partitions_is_read_in_time_linear_in_its_lines_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "wide")
  let backend = on(pool, [store(pool, schema)])
  let partitions = 2000
  let done = process.new_subject()
  list.each(eight(), fn(worker) {
    process.spawn(fn() {
      list.each(
        list.repeat(Nil, partitions / 8) |> list.index_map(fn(_, i) { i }),
        fn(i) {
          let key = "p" <> string.inspect(worker * { partitions / 8 } + i)
          let id = contract.id("fill-" <> key)
          let assert Ok(_) =
            backend.turn(
              contract.name("tabs"),
              contract.partition(key),
              backend.Entry(id, backend.Unguarded),
              fn(_) {
                #(
                  backend.Commit(
                    record: backend.Decided(
                      id:,
                      command: "",
                      outcome: backend.WasApplied(""),
                      source: backend.Direct("a test|it fills"),
                      at: timestamp.from_unix_seconds(0),
                    ),
                    lines: [
                      backend.Line(
                        id,
                        backend.Fact(
                          of: contract.name("tabs"),
                          kind: "filled",
                          body: "",
                        ),
                      ),
                    ],
                    timers: [],
                    owes: option.None,
                    settled: [],
                  ),
                  dynamic.nil(),
                )
              },
            )
          Nil
        },
      )
      process.send(done, Nil)
    })
  })
  list.each(eight(), fn(_) {
    let assert Ok(Nil) = process.receive(done, 60_000)
  })
  let started = monotonic_ms()
  let assert Ok(contents) = backend.contents(contract.name("tabs"), None)
  let took = monotonic_ms() - started
  assert list.length(contents) == partitions
  assert list.all(contents, fn(one) { list.length(one.lines) == 1 })
  assert took < 1000
}

fn eight() -> List(Int) {
  [0, 1, 2, 3, 4, 5, 6, 7]
}

// Starting while the database drops connections.

pub fn a_system_starting_while_connections_drop_says_so_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "tabs")
  let #(port, arm) = proxy_start(rig.port())
  let dropping = rig.pool_on(port, user: "shire", size: 1)
  proxy_arm(arm, Dropping)
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", document()))
  let assert Error([system.StoreUnavailable(state_machine:, reason: _)]) =
    system.start(plan, on: on(pool, [store(dropping, schema)]))
  assert state_machine == contract.name("tabs")
  // Let the pool connect again, so that it stops retrying.
  proxy_arm(arm, Passing)
}

// A lost commit.

pub fn a_lost_commit_reply_answers_unknown_and_asking_again_the_truth_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "tabs")
  let direct = tabs_on(on(pool, [store(pool, schema)]), document())
  assert system.send(direct, id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)

  // The commit reaches the server; its reply never comes back.
  let #(port, arm) = proxy_start(rig.port())
  let proxied =
    tabs_on(
      on(pool, [store(rig.pool_on(port, user: "shire", size: 1), schema)]),
      document(),
    )
  proxy_arm(arm, ReplyLost)
  let assert Unknown(CommitUnanswered(_)) =
    system.send(proxied, id("c2"), origin.a_test(), tabs.Add("t1", 5))
  // It was written: asking again answers so, and runs nothing.
  assert reads.state(direct, t1()) == Ok(Tab(open: True, total: 5))
  assert system.send(direct, id("c2"), origin.a_test(), tabs.Add("t1", 5))
    == Applied(Nil)
  assert reads.state(direct, t1()) == Ok(Tab(open: True, total: 5))

  // The commit itself never reaches the server: the same answer.
  let #(port, arm) = proxy_start(rig.port())
  let proxied =
    tabs_on(
      on(pool, [store(rig.pool_on(port, user: "shire", size: 1), schema)]),
      document(),
    )
  proxy_arm(arm, CommitLost)
  let assert Unknown(CommitUnanswered(_)) =
    system.send(proxied, id("c3"), origin.a_test(), tabs.Add("t1", 7))
  // It was not written: asking again runs it, once.
  assert reads.state(direct, t1()) == Ok(Tab(open: True, total: 5))
  assert system.send(direct, id("c3"), origin.a_test(), tabs.Add("t1", 7))
    == Applied(Nil)
  assert reads.state(direct, t1()) == Ok(Tab(open: True, total: 12))
}

// A crash before the commit.

pub fn a_crash_before_the_commit_writes_nothing_and_says_so_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "tabs")
  let direct = tabs_on(on(pool, [store(pool, schema)]), document())
  assert system.send(direct, id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  let before = snapshot(on(pool, [store(pool, schema)]), "t1")
  let #(port, arm) = proxy_start(rig.port())
  let proxied =
    tabs_on(
      on(pool, [store(rig.pool_on(port, user: "shire", size: 1), schema)]),
      document(),
    )
  // The driver crashes reading the reply to the turn's first statement,
  // the partition's lock: long before any commit was sent.
  proxy_arm(arm, RowGarbled)
  assert system.send(proxied, id("c2"), origin.a_test(), tabs.Add("t1", 5))
    == NotWritten(Unavailable)
  // Certainly nothing was written; the same id then applies, once.
  assert snapshot(on(pool, [store(pool, schema)]), "t1") == before
  assert system.send(direct, id("c2"), origin.a_test(), tabs.Add("t1", 5))
    == Applied(Nil)
  assert system.send(proxied, id("c2"), origin.a_test(), tabs.Add("t1", 5))
    == Applied(Nil)
  assert reads.state(direct, t1()) == Ok(Tab(open: True, total: 5))
}

// Isolation and grants.

/// One privilege a state machine's role is granted on one object of its own
/// schema.
type Grant {
  Grant(privileges: String, object: String)
}

/// What a state machine's role is granted on its own schema, one privilege at a
/// time, as the module documentation lists it: and nothing on any other
/// state machine's schema, whether it reads that state machine or not.
fn documented() -> List(Grant) {
  let all = ["SELECT", "INSERT", "UPDATE"]
  // Rows only open work needs, deleted when it closes; an answer owed is
  // written once and deleted when settled.
  let closed = ["SELECT", "INSERT", "UPDATE", "DELETE"]
  let settled = ["SELECT", "INSERT", "DELETE"]
  let written_once = ["SELECT", "INSERT"]
  list.flatten([
    [Grant("USAGE", "SCHEMA"), Grant("SELECT", "shire_version")],
    list.flat_map(
      [
        #("shire_partitions", all),
        #("shire_records", written_once),
        #("shire_outbox", written_once),
        #("shire_timers", all),
        #("shire_places", all),
        #("shire_calls", closed),
        #("shire_owed", settled),
        #("shire_marks", all),
        #("shire_edges", written_once),
        #("shire_tracks", closed),
        #("shire_documents", all),
      ],
      fn(one) { list.map(one.1, Grant(_, one.0)) },
    ),
    [
      // A record is written once, but for its answer, when it was owed.
      Grant("UPDATE (answer)", "shire_records"),
      Grant("USAGE", "SEQUENCE shire_track_order"),
      Grant("USAGE", "SEQUENCE shire_owed_order"),
    ],
  ])
}

fn grant_all(
  pool: pog.Connection,
  schema: postgres.Schema,
  role: String,
  grants: List(Grant),
) -> Nil {
  let name = "\"" <> postgres.schema_name(schema) <> "\""
  list.each(grants, fn(grant) {
    let on = case grant.object {
      "SCHEMA" -> "SCHEMA " <> name
      "SEQUENCE " <> sequence -> "SEQUENCE " <> name <> "." <> sequence
      table -> name <> "." <> table
    }
    let assert Ok(_) =
      exec(pool, "GRANT " <> grant.privileges <> " ON " <> on <> " TO " <> role)
    Nil
  })
}

/// Tabs, announcing, and picky, reading what tabs announced, each through
/// its own role, which holds `grants` on its own schema and nothing on the
/// other's. Everything a state machine does with its tables is done once:
/// start, send and send again, read, announce and hear, park, retry and skip,
/// arm, disarm and fire, list, and reconcile. Says which step went wrong, if
/// one did.
fn through_roles(
  pool: pog.Connection,
  as_a: pog.Connection,
  as_b: pog.Connection,
  grants: List(Grant),
) -> Result(#(postgres.Schema, postgres.Schema), String) {
  let a = installed(pool, "tabs")
  let b = installed(pool, "picky")
  grant_all(pool, a, "shire_a", grants)
  grant_all(pool, b, "shire_b", grants)
  let clock = memory.clock(at: t0())
  let backend =
    postgres.backend(
      [
        postgres.store(contract.name("tabs"), as_a, a),
        postgres.store(contract.name("picky"), as_b, b),
        postgres.store(contract.name("ledger"), pool, installed(pool, "ledger")),
      ],
      fn() { memory.now(clock) },
    )
  let assert Ok(backend) = backend
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> with_ledger
    |> system.add(tabs.definition("tabs", document()))
  let #(plan, picky_handle) =
    system.add(
      plan,
      // From now: its start is kept in its own schema.
      picky.listening(
        "picky",
        tabs.added("tabs"),
        shire.FromNow,
        storage.document(codec: codecs.term(), initial: fn(_) {
          picky.initial()
        }),
      ),
    )
  let check = fn(ok, step, then) {
    case ok {
      True -> then()
      False -> Error(step)
    }
  }
  use started <- result.try(
    system.start(plan, on: backend)
    |> result.replace_error("start"),
  )
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Ok(picky) = system.get(started, picky_handle)
  let sent = fn(id, command) {
    system.send(tabs, contract.id(id), origin.a_test(), command)
  }
  use <- check(sent("o1", tabs.Open("t1")) == Applied(Nil), "open")
  use <- check(sent("a1", tabs.Add("t1", 5)) == Applied(Nil), "add")
  use <- check(sent("a1", tabs.Add("t1", 5)) == Applied(Nil), "add again")
  use <- check(sent("a2", tabs.Add("t1", 60)) == Applied(Nil), "add too much")
  use <- check(
    reads.state(tabs, t1()) == Ok(Tab(open: True, total: 65)),
    "read",
  )
  // picky hears 5, and sets 60 aside: parked.
  use <- check(system.settle(started) |> result.is_ok, "settle")
  use <- check(reads.state(picky, t1()) == Ok([5]), "hear")
  let too_much =
    work.Deliver(
      contract.name("picky"),
      work.LineId(contract.name("tabs"), t1(), 4),
    )
  let parked = fn() {
    system.parked(started)
    |> result.map(list.map(_, fn(parked) { parked.work }))
  }
  use <- check(parked() == Ok([too_much]), "park")
  use <- check(system.retry(started, too_much) == Ok(Nil), "retry")
  use <- check(system.settle(started) |> result.is_ok, "settle again")
  use <- check(parked() == Ok([too_much]), "park again")
  use <- check(
    system.skip(started, too_much, by: "ana", because: "too much") == Ok(Nil),
    "skip",
  )
  // A reminder armed twice, then disarmed; another that fires.
  use <- check(sent("c1", tabs.Close("t1")) == Applied(Nil), "close")
  use <- check(sent("o2", tabs.Open("t2")) == Applied(Nil), "open t2")
  use <- check(sent("a3", tabs.Add("t2", 1)) == Applied(Nil), "add t2")
  memory.advance(clock, by: duration.hours(2))
  use <- check(system.settle(started) |> result.is_ok, "fire")
  use <- check(reads.armed(tabs, contract.partition("t2")) == Ok([]), "fired")
  use <- check(system.pending(started, at_most: 1000) == Ok([]), "at rest")
  // An answer owed by one turn of the tabs and settled by a later one.
  let t8 = contract.partition("t8")
  let owing =
    backend.OwedToCaller(id: contract.id("owe-t8"), command: "", since: t0())
  let forged = fn(id, outcome, owes, settled) {
    backend.turn(
      contract.name("tabs"),
      t8,
      backend.Entry(contract.id(id), backend.Unguarded),
      fn(_) {
        #(
          backend.Commit(
            record: backend.Decided(
              contract.id(id),
              "",
              outcome,
              backend.Direct("a forger|it forges"),
              t0(),
            ),
            lines: [],
            timers: [],
            owes:,
            settled:,
          ),
          dynamic.nil(),
        )
      },
    )
  }
  use <- check(
    forged("owe-t8", backend.WasOwed, option.Some(owing), []) |> result.is_ok,
    "owe",
  )
  use <- check(
    system.owed(started) |> result.map(list.length) == Ok(1),
    "list owed",
  )
  use <- check(
    forged("settle-t8", backend.WasApplied(""), option.None, [
      backend.Settled(owing:, answer: ""),
    ])
      |> result.is_ok,
    "settle owed",
  )
  use <- check(system.owed(started) == Ok([]), "owed no more")
  use report <- result.try(
    system.reconcile(started, duration.minutes(1), [])
    |> result.replace_error("reconcile"),
  )
  use <- check(report.violations == [], "reconcile clean")
  // A call the tabs made, with its row, then passed over by a
  // person, with no answer: after the reconciliation, which would find it
  // unanswered.
  let t9 = contract.partition("t9")
  let made =
    backend.turn(
      contract.name("tabs"),
      t9,
      backend.Entry(contract.id("call-t9"), backend.Unguarded),
      fn(_) {
        #(
          backend.Commit(
            record: backend.Decided(
              contract.id("call-t9"),
              "",
              backend.WasApplied(""),
              backend.Direct("a forger|it forges"),
              t0(),
            ),
            lines: [
              backend.Line(
                contract.id("call-t9"),
                backend.Call(outside: "mail", body: "hi"),
              ),
            ],
            timers: [],
            owes: option.None,
            settled: [],
          ),
          dynamic.nil(),
        )
      },
    )
  use <- check(result.is_ok(made), "call")
  let call = work.Call(work.LineId(contract.name("tabs"), t9, 1))
  let parked = work.Parked(work.Conflict, t0())
  use <- check(
    backend.keep_track(call, work.Track(1, 1, None, None, parked)) == Ok(Nil),
    "park the call",
  )
  use <- check(
    backend.pass_over(
      call,
      work.Track(1, 1, None, None, work.Skipped("ana", "no mailer", t0())),
      None,
    )
      == Ok(True),
    "pass the call over",
  )
  Ok(#(a, b))
}

pub fn a_state_machines_role_needs_exactly_its_documented_grants_test() {
  use pool <- rig.on_postgres()
  let as_a = rig.pool(user: "shire_a", size: 2)
  let as_b = rig.pool(user: "shire_b", size: 2)
  // With the grants documented, everything works.
  let assert Ok(#(a, b)) = through_roles(pool, as_a, as_b, documented())
  // Without any one of them, something does not.
  list.each(documented(), fn(missing) {
    let fewer = list.filter(documented(), fn(grant) { grant != missing })
    case through_roles(pool, as_a, as_b, fewer) {
      Error(_) -> Nil
      Ok(_) ->
        panic as {
          "not needed: " <> missing.privileges <> " ON " <> missing.object
        }
    }
  })
  // Nothing more: neither role can read or write the other's tables, nor
  // change or remove what its own state machine wrote.
  let refused = fn(pool, sql) {
    let assert Error(pog.PostgresqlError(code: "42501", ..)) = exec(pool, sql)
    Nil
  }
  let in = fn(schema, table) {
    "\"" <> postgres.schema_name(schema) <> "\"." <> table
  }
  refused(
    as_b,
    "INSERT INTO " <> in(a, "shire_records") <> " VALUES ('t1', 'x', 'd', NULL)",
  )
  refused(as_b, "SELECT * FROM " <> in(a, "shire_outbox"))
  refused(as_a, "UPDATE " <> in(b, "shire_places") <> " SET next = 1")
  refused(as_a, "SELECT * FROM " <> in(b, "shire_documents"))
  list.each([#(as_a, a), #(as_b, b)], fn(one) {
    let #(role, schema) = one
    refused(role, "UPDATE " <> in(schema, "shire_outbox") <> " SET body = ''")
    refused(role, "DELETE FROM " <> in(schema, "shire_outbox"))
    refused(
      role,
      "UPDATE " <> in(schema, "shire_records") <> " SET command = ''",
    )
    refused(role, "DELETE FROM " <> in(schema, "shire_records"))
    refused(
      role,
      "UPDATE " <> in(schema, "shire_version") <> " SET version = 2",
    )
    refused(role, "DELETE FROM " <> in(schema, "shire_timers"))
    refused(role, "DELETE FROM " <> in(schema, "shire_partitions"))
    refused(role, "TRUNCATE " <> in(schema, "shire_places"))
  })
}

// Foreign functions and small helpers.

type Arm

type Loss {
  ReplyLost
  CommitLost
  RowGarbled
  Dropping
  Passing
}

@external(erlang, "postgres_test_ffi", "proxy_start")
fn proxy_start(target: Int) -> #(Int, Arm)

@external(erlang, "postgres_test_ffi", "proxy_arm")
fn proxy_arm(arm: Arm, loss: Loss) -> Nil

@external(erlang, "postgres_test_ffi", "monotonic_ms")
fn monotonic_ms() -> Int
