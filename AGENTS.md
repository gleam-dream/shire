# Agent Instructions

## About this repo

`canton` (working name) turns a business area into an isolated context: pure
rules per partition that decide on its commands, react to what it hears
and fire its own timers, one transaction per turn under a partition lock, a transactional outbox with a relay, timers as rows, workflows
as state machines, and a reconciliation, on a backend behind one port, with
an in-memory backend used for deterministic simulation testing. Erlang
target. The Postgres backend is its own package, `canton_postgres` in
`postgres/`, built on this package's public API only.

It is under design: [docs/design.md](docs/design.md) is the accepted design,
and the public API exists in part. Built so far:

| Module              | Holds                                                                                                                     |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| `canton`            | what a context is defined with: the builder, decisions, reactions, effects, answers                                       |
| `canton/contract`   | the handles others talk to a context through, and their codecs                                                            |
| `canton/storage`    | how a context keeps its state                                                                                             |
| `canton/system`     | running: plans, start-time checks, edges, send and read, origins, stepping, parked work, armed timers, the reconciliation |
| `canton/workflow`   | workflows as state machines waiting on sets of deadlines, lifted onto the builder                                         |
| `canton/work`       | the work a system steps through, as data                                                                                  |
| `canton/backend`    | the port a backend implements                                                                                             |
| `canton/memory`     | the memory backend, its clock and its storage                                                                             |
| `canton/testing`    | checks for what an author writes: a storage against its `decide` and `evolve`                                             |
| `canton/simulation` | faults injected around any backend, and seeded runs of a scenario that replay                                             |
| `canton/driver`     | the supervised process that runs a started system: bounded takes, backoff, sleeping until the next wake, nudges           |

Only `canton/driver` owns a process; nothing else in the core does.

## Layout

| Path            | Holds                                                                                             |
| --------------- | ------------------------------------------------------------------------------------------------- |
| `src/`          | The core package `canton`.                                                                        |
| `integrations/` | Planned, not yet created: optional packages, each its own Gleam package that depends on the core. |
| `test/`         | The core's gleeunit tests: what is about canton alone and uses no shared fixture.                 |
| `conformance/`  | The package `canton_conformance`: the scenarios every backend must pass, and their runner.        |
| `postgres/`     | The Postgres backend, the package `canton_postgres`: its own `gleam.toml`, `src/`, `test/`.       |

The core never depends on an integration, nor on `conformance/` or `postgres/`.

## Tooling

- `nix develop` (or direnv): dev shell with `gleam`, Erlang/OTP 29, `rebar3`, `lefthook` and PostgreSQL 17, for every package.
- `nix fmt`: formats the repository via treefmt (`gleam format`, `nixfmt`, `prettier`).
- `nix flake check`: fails iff the tree is not formatted.
- `lefthook install`: the pre-commit hook formats staged files and re-stages them, then runs `gleam build --warnings-as-errors` and `gleam test` in the core, then in `conformance/`, then in `postgres/`. Commit from inside the dev shell.
- The scenarios every backend runs are the package `canton_conformance` in `conformance/`, which depends on the core by path: under `conformance/src/canton_conformance/`, the modules of scenarios, with the fixtures (`support/`) and the reference flow (`flow/`) they use. A scenario is a private function of a rig (`canton_conformance/rig`, the backend under test) that names no backend, listed in its module's `scenarios()` with `scenario.of`; `canton_conformance.scenarios()` lists every module's. A scenario left out of its list is an unused function, which the build refuses; `conformance/test/registration_test.gleam` checks that each module of scenarios exports its list alone and that every list is in the run. A backend proves itself with one test module: `canton_conformance.tests(on: its_rig)`, each scenario an EUnit test named after the scenario and the backend. The memory backend's run is `conformance/test/memory_test.gleam`; the Postgres package's is `postgres/test/conformance_test.gleam`, with its rig in `postgres/test/rig.gleam`. A change to a scenario is a change to what every backend must pass.
- `conformance/test/` also holds the tests on memory only that use the shared fixtures (`canton/`, `acceptance/`, `flow_simulate`), since the core cannot depend on the package that holds them. What only Postgres can show is under `postgres/test/postgres/`.
- `postgres/scripts/test-db.sh start|stop|status`: a private PostgreSQL cluster for the Postgres package's tests, its data in `postgres/.test-db/` (git-ignored), on 127.0.0.1 port 54421 (`CANTON_TEST_PGPORT` overrides it). Each start recreates the `canton_test` database. With no test database running, the Postgres package's `gleam test` prints `*** Postgres tests SKIPPED ...` once and passes; set `CANTON_REQUIRE_POSTGRES=1` to make a missing database fail the run instead. The pre-commit hook works either way.
- In `postgres/`, `gleam run -m canton_bench` and `gleam run -m flow_bench`, with the test database running, print rough Postgres numbers; `gleam run -m flow_chaos` runs the reference flow on Postgres under faults.
- Each sweep has its own variable. `CANTON_SEEDS` (default 150) sets the seeds of the seven scenarios in `conformance/test/canton/simulation_test.gleam` only: `CANTON_SEEDS=5000 gleam test`, in `conformance/`, runs more and prints seeds per second. `CANTON_FLOW_SEEDS` (default 8) sets the flow's simulation in `conformance/test/acceptance/simulation_test.gleam`. The long flow sweep is `FIRST=1 SEEDS=2000 gleam run -m flow_simulate` in `conformance/` (`conformance/test/flow_simulate.gleam`). A failure names its seed; `simulation.replay` reruns it from its trace.
- `scripts/negative.sh` checks the negative proofs in `docs/negative/`: each is code the API must refuse to compile, built alone in a scratch project beside a copy of `test/readme_account.gleam`, and must fail with the error recorded beside it (`scripts/negative.sh record` writes them anew). It resolves the scratch project's dependencies from Hex.
- Dependencies use Hex version requirements, and `manifest.toml` is the lock. Update one with `gleam deps update <package>`.

## Validation

```sh
nix flake check
nix develop --command gleam build --warnings-as-errors
nix develop --command gleam test
nix develop --command sh -c 'cd conformance && gleam build --warnings-as-errors && gleam test'
nix develop --command sh -c 'cd postgres && gleam build --warnings-as-errors && scripts/test-db.sh start && CANTON_REQUIRE_POSTGRES=1 gleam test; s=$?; scripts/test-db.sh stop; exit $s'
```

## Rules

- Build test first: write a failing test, see it fail for the right reason, then write the code.
- `postgres/` uses the core's public API only: nothing marked internal, nothing under `canton/internal`, none of the core's foreign modules. What it misses belongs in the core's port, not in a workaround there.
- Nothing under the core's `src/` is there for tests: scenarios, fixtures and the reference flow live in `conformance/`, and the core's `src/` does not mention that package.
- The library is general-purpose: do not name any application that uses it, in code, docs, tests or commits.
- Do not invent API or design claims in documentation ahead of the code that realizes them.
- The README's usage examples are `test/readme_account.gleam` and `test/readme_example.gleam`, copied whole; `test/readme_test.gleam` runs them and fails when a copy differs. Change both together.
- When a change alters the public API, update `docs/design.md` in the same change: it states the accepted rules, not their history.

## Commit messages

Use a conventional subject (`feat: …`, `fix: …`, `chore: …`) and an optional
explanatory body. Do not add any commit footers or trailers, including
`Co-authored-by`, `Signed-off-by`, `Reviewed-by`, `Acked-by`, or tool/AI
attribution. Do not use `git commit --signoff` or let an automated tool append
a footer. Commits are GPG-signed; never commit with `--no-verify`.
