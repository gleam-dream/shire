# Folio pilot: case review queue

A deployable sample consumer of Folio's public API (`folio`, `folio/context`,
`folio/workflow`, `folio/storage`, `folio/runtime`). It performs **no external
actions**: the only side effects are rows in its own PostgreSQL schema.

## Model

One `cases` record per case id (`status`, `revision`, `due_ms`) is shared by four
workflows, all rooted on the case id:

| Workflow | Command | Accepted answer | Refusals |
| --- | --- | --- | --- |
| `open` | `OpenCase(case_id, sla_ms)` | due time (ms) | `already_exists`, `invalid_duration` |
| `extend` | `Extend(case_id, extra_ms)` | new due time | `unknown_case`, `not_open`, `invalid_duration` |
| `resolve` | `Resolve(case_id)` | – | `unknown_case`, `not_open` |
| `deadline` (timer) | `Deadline(case_id, revision)` | – | `stale_timer` |

- `open` and `extend` durably arm the SLA slot `sla.<case>`; re-arming replaces the
  timer and bumps the revision. `resolve` disarms it.
- A deadline only escalates when the case is still `open` **and** its revision
  matches the one armed. A stale, duplicated or replayed timer is refused.
- Durations are 1 ms .. 30 days. Time is the database clock (Unix ms).
- `submit` is idempotent per request id: repeating the same id and payload
  returns the original outcome; reusing an id with a different payload fails.

## Configuration (environment only)

| Variable | Default | Notes |
| --- | --- | --- |
| `FOLIO_SOCKET` | – | Unix socket directory; overrides `PGHOST` |
| `PGHOST` | `localhost` | |
| `PGPORT` | `5432` | |
| `PGDATABASE` | `postgres` | |
| `PGUSER` | `folio_test` | |
| `PGPASSWORD` | unset | optional, never printed |
| `PILOT_SCHEMA` | `casedesk` | context / schema name |
| `PILOT_POOL_SIZE` | `8` | 1..100 |
| `PILOT_POLL_MS` | `200` | delivery worker idle poll, 1..60000 |

Run `migrate` with the schema-owner role; `serve`, `submit` and `inspect` only
need DML on the context tables (see `examples/src/deployment.gleam` grants).

## Commands (run from `pilot/`)

```sh
export FOLIO_SOCKET=/path/to/socket/dir   # port 5432, db postgres, user folio_test

gleam run -- smoke memory                 # no database needed
gleam run -- smoke                        # memory, then PostgreSQL in schema casedesk_smoke
gleam run -- migrate                      # install/upgrade + verify schema casedesk
gleam run -- submit req-1 open case-42 60000
gleam run -- submit req-1 open case-42 60000   # same outcome (idempotent)
gleam run -- submit req-2 extend case-42 30000
gleam run -- inspect case-42
gleam run -- serve 5                      # run worker 5 s, then drain and stop
gleam run -- serve                        # run until SIGTERM
gleam run -- submit req-3 resolve case-42
gleam run -- inspect                      # backlog and quarantine only
```

Exit status: `0` on success, including business refusals (printed as
`refused <reason>`); `1` on faults, configuration or usage errors.

`smoke` (PostgreSQL part) migrates twice, opens a case with a 300 ms SLA,
checks idempotent resubmission, extends a second case and proves an old-revision
deadline is refused, resolves a third, then starts the same supervised tree as
`serve`, waits for the first case to escalate, stops gracefully, checks the other
cases were untouched, and replays the original request. Case ids are unique per
run, so it can be re-run against the same database.

## Service lifecycle

`serve` starts a rest-for-one supervisor: the pog pool, then the Folio delivery
worker (`runtime.supervised`), which opens and validates the store on every
(re)start. On SIGTERM (or after `serve <seconds>`) the supervisor is stopped: the
worker finishes its in-flight turn (10 s shutdown budget), then the pool closes.
Pending deadlines stay in PostgreSQL and are delivered by the next instance.
Failing deliveries are retried with backoff and quarantined after repeated
failure; see them with `inspect`, fix the cause, then resume with
`runtime.resume`.

## Erlang shipment

```sh
gleam export erlang-shipment
build/erlang-shipment/entrypoint.sh run migrate
build/erlang-shipment/entrypoint.sh run serve
```

Arguments after `run` reach the CLI unchanged; configuration is the same
environment variables.
