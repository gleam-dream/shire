# shire_postgres

The Postgres backend of [shire](../README.md) (working names): every promise
of shire's backend port kept on PostgreSQL, through `pog`. Each state machine
lives in a schema of its own, reached through its own pool; a turn is one
transaction under its partition row's lock. It is built on shire's public API
alone, and its test suite runs on it every scenario of
[shire_conformance](../conformance/), the scenarios every backend of shire must
pass (`test/conformance_test.gleam`, with its rig in `test/rig.gleam`).
[docs/design.md](docs/design.md) is its design.

## Using it

```gleam
import shire/contract
import shire/system
import shire_postgres as postgres

let assert Ok(schema) = postgres.schema("orders")
let assert Ok(Nil) = postgres.install(pool, schema)
let assert Ok(backend) =
  postgres.backend(
    stores: [postgres.store(state_machine: contract.name("orders"), connection: pool, schema:)],
    clock: postgres.wall_clock,
  )
let assert Ok(running) = system.start(plan, on: backend)
```

A state machine keeps its state with `storage.document(codec:, initial:)`, on
any backend, or with an author's own SQL storage through
`postgres.connection(turn)`. An application with a migration tool applies
`postgres.migrations(schema)` instead of `install`.

## Running the tests

From this directory, inside the repository's dev shell. The tests need the
private test cluster; start it first and stop it after:

```sh
nix develop --command sh -c 'scripts/test-db.sh start && SHIRE_REQUIRE_POSTGRES=1 gleam test; s=$?; scripts/test-db.sh stop; exit $s'
```

Without a running test database, `gleam test` skips the Postgres tests and says
so; `SHIRE_REQUIRE_POSTGRES=1` makes that a failure. `SHIRE_TEST_PGPORT`
sets the port (54421 by default), for the script and the tests alike.

With the cluster running, the chaos run and the benches:

```sh
CHAOS_SEED=1 nix develop --command gleam run -m flow_chaos
nix develop --command gleam run -m flow_bench
nix develop --command gleam run -m shire_bench
```
