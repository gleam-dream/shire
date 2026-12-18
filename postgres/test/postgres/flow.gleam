//// The reference flow on Postgres, on pools the test makes.

import gleam/int
import gleam/list
import pog
import rig
import shire/contract
import shire/memory
import shire_conformance/flow/app.{type App, names, plan, start, t0}
import shire_conformance/flow/state
import shire_postgres as postgres

/// The stores of the flow's state machines on `pool`, each in a fresh schema,
/// installed.
pub fn stores(pool: pog.Connection) -> List(postgres.Store) {
  stores_on(pool, pool)
}

/// The same, installed through `install` and run through `run`.
pub fn stores_on(
  install: pog.Connection,
  run: pog.Connection,
) -> List(postgres.Store) {
  list.map(names(), fn(name) {
    let schema = rig.fresh_schema(contract.name_text(name))
    let assert Ok(Nil) = postgres.install(install, schema)
    postgres.store(name, run, schema)
  })
}

/// A fresh flow on Postgres through `pool`, with the points listener.
pub fn on_pool(pool: pog.Connection) -> App {
  on_pools(install: pool, run: pool)
}

/// A fresh flow on Postgres, installed through `install`, run through
/// `run`.
pub fn on_pools(
  install install: pog.Connection,
  run run: pog.Connection,
) -> App {
  let tag = "app" <> int.to_string(state.unique())
  let clock = memory.clock(at: t0())
  let assert Ok(backend) =
    postgres.backend(stores_on(install, run), fn() { memory.now(clock) })
  let #(plan, handles) = plan(rig.postgres(), tag, True)
  start(tag, rig.postgres(), clock, backend, plan, handles)
}
