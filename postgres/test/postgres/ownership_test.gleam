//// A run owns what it makes on the test database: its schemas carry its
//// tag, and a sweep takes the schemas of runs that no longer run, never
//// those of a run alive, nor the sweeping run's own.

import gleam/erlang/process
import gleam/int
import pog
import rig
import shire_postgres as postgres
import test_run

pub fn a_sweep_takes_only_what_no_live_run_holds_test() {
  use pool <- rig.on_postgres
  // A run alive: another session holds its tag.
  let #(holder, close) =
    rig.closable_pool_on(rig.port(), user: "shire", size: 1)
  let live = test_run.hold_any(holder)
  let live_schema = test_run.prefix(live) <> "live"
  // A run gone: nobody holds its tag.
  let gone = test_run.hold_any(holder)
  test_run.release(holder, gone)
  let gone_schema = test_run.prefix(gone) <> "gone"
  // The sweeping run's own.
  let own_schema = postgres.schema_name(rig.fresh_schema("own"))
  create(pool, live_schema)
  create(pool, gone_schema)
  create(pool, own_schema)
  let _ = rig.sweep()
  assert exists(pool, live_schema)
  assert !exists(pool, gone_schema)
  assert exists(pool, own_schema)
  // Once its session ends, the live run is gone too.
  close()
  assert swept(pool, live_schema, 50)
}

fn swept(pool: pog.Connection, schema: String, tries: Int) -> Bool {
  let _ = rig.sweep()
  case exists(pool, schema), tries {
    False, _ -> True
    True, 0 -> False
    True, _ -> {
      process.sleep(100)
      swept(pool, schema, tries - 1)
    }
  }
}

fn create(pool: pog.Connection, schema: String) -> Nil {
  let assert Ok(_) =
    pog.query("CREATE SCHEMA \"" <> schema <> "\"") |> pog.execute(pool)
  Nil
}

fn exists(pool: pog.Connection, schema: String) -> Bool {
  let assert Ok(returned) =
    pog.query("SELECT 1 FROM pg_namespace WHERE nspname = $1")
    |> pog.parameter(pog.text(schema))
    |> pog.execute(pool)
  returned.count == 1
}

pub fn a_tag_names_and_is_read_back_test() {
  let tag = 1 + int.random(2_000_000_000)
  let assert Ok(_) = postgres.schema(test_run.prefix(tag) <> "x")
  assert test_run.tag_of(test_run.prefix(tag) <> "x") == Ok(tag)
  assert test_run.tag_of("public") == Error(Nil)
  assert test_run.tag_of("tabs") == Error(Nil)
}
