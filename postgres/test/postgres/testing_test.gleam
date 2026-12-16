//// The storage check on an author's own SQL storage, of two tables.

import canton/contract
import canton/testing.{StateDiffers}
import canton_postgres as postgres
import conformance/support/tabs.{Tab}
import conformance/testing_test as conformance_testing
import gleam/time/timestamp
import postgres/split_tab
import rig

pub fn an_authors_two_table_storage_conforms_and_its_flaw_is_caught_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let assert Ok(Nil) = postgres.install(pool, schema)
  split_tab.install(pool, schema)
  let assert Ok(backend) =
    postgres.backend(
      [postgres.store(contract.name("tabs"), pool, schema)],
      fn() { timestamp.from_unix_seconds(0) },
    )
  assert conformance_testing.conforms(
      split_tab.storage(schema, forgets_closing: False),
      backend,
      "tabs",
    )
    == Ok(Nil)
  // Again, on another partition's worth of tables, with the flaw.
  let schema = rig.fresh_schema("tabs")
  let assert Ok(Nil) = postgres.install(pool, schema)
  split_tab.install(pool, schema)
  let assert Ok(backend) =
    postgres.backend(
      [postgres.store(contract.name("tabs"), pool, schema)],
      fn() { timestamp.from_unix_seconds(0) },
    )
  assert conformance_testing.conforms(
      split_tab.storage(schema, forgets_closing: True),
      backend,
      "tabs",
    )
    == Error(StateDiffers(
      after: 4,
      loaded: Tab(open: True, total: 5),
      expected: Tab(open: False, total: 5),
    ))
}
