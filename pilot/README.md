# Folio pilot: case review desk

A deployable command-line consumer of Folio's public API
(`folio/context`, `folio/workflow`, `folio/storage`, `folio/runtime`,
`folio/columns`, `folio/codec`, `folio/data`; there is no root `folio`
module). It performs no external
actions: its only side effects are rows in its own PostgreSQL schema. No
deployment of it is recorded in this repository.

## Model

[`src/pilot/casedesk.gleam`](src/pilot/casedesk.gleam) declares one records
table and two workflows over it, both rooted on the case id.

`cases` has one row per case: `case_id` (key), `status` (`open`,
`escalated`, `resolved`), `revision` and `due_ms`.

| Workflow | Command | Accepted answer | Refusals |
| --- | --- | --- | --- |
| `manage` | `OpenCase(case_id, sla_ms)` | `Scheduled(due)`, due = now + sla | `already_exists`, `invalid_duration` |
| `manage` | `Extend(case_id, extra_ms)` | `Scheduled(due)`, due = previous due + extra | `unknown_case`, `not_open`, `invalid_duration` |
| `manage` | `Resolve(case_id)` | `ClosedCase` | `unknown_case`, `not_open` |
| `deadline` | `Deadline(case_id, revision)` | `Nil` | `stale_timer` |

- Opening sets revision 1. Every later accepted change adds one: extend,
  resolve, and escalation by the deadline.
- `manage` arms the slot `sla` on open and extend, which replaces any earlier
  timer, and disarms it on resolve. The timer carries the revision it was
  armed for.
- `deadline` escalates only if the case is open, the revision matches and
  the due time has passed. Otherwise it refuses with `stale_timer`, so a
  stale, duplicated or early timer changes nothing.
- Resolve accepts an open or an escalated case. Extend accepts only an open
  one.
- Durations are 1 ms to 30 days. `submit` uses the database clock
  (`runtime.now`, Unix ms), which is also the delivery worker's clock.
- A request id is a Folio message ID. Repeating it with the same command
  returns the original outcome; with another command it fails with
  `ReusedId`.

## Configuration (environment only)

[`src/pilot/config.gleam`](src/pilot/config.gleam):

| Variable | Default | Notes |
| --- | --- | --- |
| `FOLIO_SOCKET` | unset | Unix socket directory; overrides `PGHOST` |
| `PGHOST` | `localhost` | A host not starting with `/` uses verified TLS |
| `PGPORT` | `5432` | 1..65535 |
| `PGDATABASE` | `postgres` | |
| `PGUSER` | `folio_test` | |
| `PGPASSWORD` | unset | Optional; never printed |
| `PILOT_SCHEMA` | `casedesk` | Context and schema name |
| `PILOT_POOL_SIZE` | `8` | 1..100 |
| `PILOT_POLL_MS` | `200` | Delivery worker idle poll, 1..60000 |

Run `migrate` as the schema owner. `serve`, `submit` and `inspect` run as a
restricted role. The gate creates it after `migrate` with these grants
([`scripts/check`](../scripts/check)):

```sql
CREATE ROLE desk_app LOGIN;
GRANT USAGE ON SCHEMA casedesk TO desk_app;
GRANT SELECT ON ALL TABLES IN SCHEMA casedesk TO desk_app;
GRANT INSERT, UPDATE, DELETE ON casedesk.cases, casedesk.folio_instances, casedesk.folio_pending TO desk_app;
GRANT INSERT ON casedesk.folio_journal TO desk_app;
```

## Commands (run from `pilot/`)

```sh
export FOLIO_SOCKET=/path/to/socket/dir   # port 5432, database postgres, user folio_test

gleam run -- smoke memory                  # no database needed
gleam run -- smoke                         # memory, then PostgreSQL in schema casedesk_smoke
gleam run -- migrate                       # install or upgrade, then verify, schema casedesk
gleam run -- submit req-1 open case-42 60000
gleam run -- submit req-1 open case-42 60000   # same output: the recorded outcome
gleam run -- submit req-2 extend case-42 30000
gleam run -- inspect case-42               # the case, then backlog and quarantine
gleam run -- serve 5                       # run the worker for 5 s, then stop
gleam run -- serve                         # run until SIGTERM
gleam run -- submit req-3 resolve case-42
gleam run -- inspect                       # backlog and quarantine only
```

`submit` prints `accepted due_ms=<n>`, `accepted`, or `refused <reason>`,
followed by `request=<id>`. `inspect` prints `case <id> status=… revision=…
due_ms=…`, then `backlog pending=… due=… quarantined=… oldest_due_ms=…`,
then one line per quarantined item.

Exit status is `0` on success, including business refusals, and `1` on
faults, configuration errors and usage errors.

`smoke memory` runs every rule on a memory store with a logical clock:
idempotent repeat, a reused id, a duplicate case, a timer fetched before an
extension (then `Obsolete`), a stale timer, escalation, resolve disarming
the timer, and invalid durations.

`smoke` then uses the schema `<PILOT_SCHEMA>_smoke`: it migrates twice,
opens case A with a 300 ms SLA and repeats the request, opens case B and
extends it by ten minutes, submits a stale deadline for B directly, opens
and resolves case C, starts the same supervision tree as `serve`, waits for
A to escalate, stops, checks that B and C are unchanged, replays the first
request and checks that nothing is quarantined. Case ids are unique per run,
so it can run again against the same database.

## Service lifecycle

`serve` starts a rest-for-one supervisor with the `pog` pool, then the
delivery worker. The worker's start function opens and validates the store,
so every restart re-checks the schema. The supervisor tolerates five
restarts in 30 seconds. On SIGTERM, or after `serve <seconds>`, the CLI stops
the supervisor: the worker finishes its current delivery within its
ten-second shutdown timeout, then the pool closes. If the whole stop takes
more than 30 seconds the command exits with `1`. Pending deadlines stay in
PostgreSQL for the next instance.

The worker prints `delivered id=… to=… late_ms=…` for each delivery,
`delayed id=… to=… fault=…` for each failed attempt, and
`store unavailable fault=…` when polling fails. A delivery that keeps
failing is quarantined; `inspect` lists it. The CLI has no command to resume
it; call `runtime.resume` (see [OPERATIONS.md](../OPERATIONS.md#quarantine-and-repair)).

## What the gate checks

The pilot section of [`scripts/check`](../scripts/check) checks formatting,
builds with warnings as errors, runs `smoke`, exports an Erlang shipment,
runs `migrate` from it as the owner, and creates `desk_app` with the grants
above. As `desk_app` it then:

1. submits `open test-case 100` twice under one request id and expects
   identical `accepted` output;
2. runs `serve 1` and expects `inspect test-case` to show
   `status=escalated revision=2`;
3. resolves the case;
4. starts `serve 15`, sends SIGTERM once it prints `serving`, and expects
   `stopping (SIGTERM)` and `stopped` in its output;
5. expects `inspect test-case` to show `status=resolved revision=3`.

## Erlang shipment

```sh
gleam export erlang-shipment
build/erlang-shipment/entrypoint.sh run migrate
build/erlang-shipment/entrypoint.sh run serve
```

Arguments after `run` reach the CLI unchanged. Configuration is the same
environment variables.
