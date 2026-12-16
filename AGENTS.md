# Agent Instructions

## About this repo

`canton` (working name) turns a business area into an isolated context: pure
rules per partition that decide on its commands and react to its own
signals, one transaction per turn under a partition lock, a transactional outbox with a relay, timers as rows, workflows
as state machines, and a reconciliation, with a Postgres backend and an
in-memory twin used for deterministic simulation testing. Erlang target.

It is under design: [docs/design.md](docs/design.md) is the accepted design,
and the public API exists in part. Built so far:

| Module              | Holds                                                                                                                     |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| `canton`            | what rules are written with: deciders, decisions, effects, answers, definitions                                           |
| `canton/contract`   | the handles others talk to a context through, and their codecs                                                            |
| `canton/storage`    | how a context keeps its state                                                                                             |
| `canton/system`     | running: plans, start-time checks, edges, send and read, origins, stepping, parked work, armed timers, the reconciliation |
| `canton/workflow`   | workflows as state machines waiting on sets of deadlines, compiled to a decider                                           |
| `canton/work`       | the work a system steps through, as data                                                                                  |
| `canton/backend`    | the port a backend implements                                                                                             |
| `canton/memory`     | the memory backend, its clock and its storage                                                                             |
| `canton/postgres`   | the Postgres backend, its tables and their install, and its document storage                                              |
| `canton/testing`    | checks for what an author writes: a storage against its decider                                                           |
| `canton/simulation` | faults injected around any backend, and seeded runs of a scenario that replay                                             |
| `canton/driver`     | the supervised process that runs a started system: bounded takes, backoff, sleeping until the next wake, nudges           |

Only `canton/driver` owns a process; nothing else in the core does.

## Layout

| Path            | Holds                                                                                             |
| --------------- | ------------------------------------------------------------------------------------------------- |
| `src/`          | The core package `canton`.                                                                        |
| `integrations/` | Planned, not yet created: optional packages, each its own Gleam package that depends on the core. |
| `test/`         | The core's gleeunit tests.                                                                        |

The core never depends on an integration.

## Tooling

- `nix develop` (or direnv): dev shell with `gleam`, Erlang/OTP 29, `rebar3`, `lefthook` and PostgreSQL 17.
- `nix fmt`: formats the repository via treefmt (`gleam format`, `nixfmt`, `prettier`).
- `nix flake check`: fails iff the tree is not formatted.
- `lefthook install`: the pre-commit hook formats staged files and re-stages them, then runs `gleam build --warnings-as-errors` and `gleam test`. Commit from inside the dev shell.
- `scripts/test-db.sh start|stop|status`: a private PostgreSQL cluster for the tests, its data in `.test-db/` (git-ignored), on 127.0.0.1 port 54421 (`CANTON_TEST_PGPORT` overrides it). Each start recreates the `canton_test` database.
- The scenarios every backend runs live in `test/conformance/`, with the fixtures (`support/`) and the reference flow (`flow/`) they use: plain `*_test` functions that begin `use rig <- rig.each()` and name no backend. `test/rig.gleam` is the backend under test: here it runs each scenario on the memory backend, then on Postgres. The tests under `test/postgres/` run on Postgres only; the rest of `test/` runs on memory only. With no test database running, `gleam test` runs the memory runs, prints `*** Postgres tests SKIPPED ...` once, and passes; set `CANTON_REQUIRE_POSTGRES=1` to make a missing database fail the run instead. The pre-commit hook works either way.
- `gleam run -m canton_bench`, with the test database running, prints rough Postgres numbers.
- Each sweep has its own variable. `CANTON_SEEDS` (default 150) sets the seeds of the five scenarios in `test/canton/simulation_test.gleam` only: `CANTON_SEEDS=5000 gleam test` runs more and prints seeds per second. `CANTON_FLOW_SEEDS` (default 8) sets the flow's simulation in `test/acceptance/simulation_test.gleam`. The long flow sweep is `FIRST=1 SEEDS=2000 gleam run -m flow_simulate` (`test/flow_simulate.gleam`). A failure names its seed; `simulation.replay` reruns it from its trace.
- Dependencies use Hex version requirements, and `manifest.toml` is the lock. Update one with `gleam deps update <package>`.

## Validation

```sh
nix flake check
nix develop --command gleam build --warnings-as-errors
nix develop --command sh -c 'scripts/test-db.sh start && CANTON_REQUIRE_POSTGRES=1 gleam test; s=$?; scripts/test-db.sh stop; exit $s'
```

## Rules

- Build test first: write a failing test, see it fail for the right reason, then write the code.
- The library is general-purpose: do not name any application that uses it, in code, docs, tests or commits.
- Do not invent API or design claims in documentation ahead of the code that realizes them.
- The README's usage example is `test/readme_example.gleam`, copied whole; `test/readme_test.gleam` runs it and fails when the two differ. Change both together.
- When a change alters the public API, update `docs/design.md` in the same change: it states the accepted rules, not their history.

## Commit messages

Use a conventional subject (`feat: …`, `fix: …`, `chore: …`) and an optional
explanatory body. Do not add any commit footers or trailers, including
`Co-authored-by`, `Signed-off-by`, `Reviewed-by`, `Acked-by`, or tool/AI
attribution. Do not use `git commit --signoff` or let an automated tool append
a footer. Commits are GPG-signed; never commit with `--no-verify`.
