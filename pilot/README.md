# Shire pilot: case review desk

A deployable command-line consumer of Shire's public API
(`shire/context`, `shire/workflow`, `shire/port`, `shire/runtime`,
`shire/codec`; there is no root `shire` module). It performs no external
actions: its only side effects are rows in its own PostgreSQL schema,
`casedesk`, and Cigogne's record of applied migrations. No deployment of it
is recorded in this repository.

## Follow one case

[Shire](../README.md) · [Architecture](../DESIGN.md) · [Operating guide](../OPERATIONS.md)

Run `scripts/check pilot` from the repository root for the
[packaged exercise](#what-the-gate-checks) on disposable databases.
For a manual rehearsal, follow [configuration](#configuration-environment-only),
[roles](#roles), [commands](#commands-run-from-pilot) and
[release and rollback](#install-release-and-roll-back).

A clerk opens a case. The management turn stores the due time and arms a
deadline in the same commit. An extension changes the case revision and
replaces the deadline. The deadline workflow reads the same row. It can
escalate only the revision it was given. A process restart between these
steps needs no in-memory timer recovery.

## Model

[`src/pilot/casedesk.gleam`](src/pilot/casedesk.gleam) declares two
workflows over one case, both rooted on the case id, and their ports: one set
for PostgreSQL, one for memory.

`casedesk.cases` has one row per case: `case_id` (key), `status` (`open`,
`escalated`, `resolved`), `revision` and `due_ms`. The files in
[`priv/migrations`](priv/migrations) create it and Shire's own tables, and a
shipment carries them. The queries are the files in
[`src/pilot/sql`](src/pilot/sql); after changing one, or a migration, run
`scripts/generate pilot` from the repository's root.

| Workflow | Command | Accepted answer | Refusals |
| --- | --- | --- | --- |
| `manage` | `OpenCase(case_id, sla_ms)` | `Scheduled(due)`, due = now + sla | `already_exists`, `invalid_duration` |
| `manage` | `Extend(case_id, extra_ms)` | `Scheduled(due)`, due = previous due + extra | `unknown_case`, `not_open`, `invalid_duration` |
| `manage` | `Resolve(case_id)` | `ClosedCase` | `unknown_case`, `not_open` |
| `deadline` | `Deadline(case_id, revision)` | `Nil` | `stale_timer` |

- Opening sets revision 1. Every later accepted change adds one: extend,
  resolve, and escalation by the deadline.
- `manage` arms the deadline `sla` on open and extend, which replaces any earlier
  timer, and disarms it on resolve. The timer carries the revision it was
  armed for.
- `deadline` escalates only if the case is open, the revision matches and
  the due time has passed. Otherwise it refuses with `stale_timer`, so a
  stale, duplicated or early timer changes nothing.
- Resolve accepts an open or an escalated case. Extend accepts only an open
  one.
- Durations are 1 ms to 30 days. `submit` uses the database clock
  (`runtime.now`), which is also the delivery worker's clock.
- A request id is a Shire message ID. Repeating it with the same command
  returns the original outcome; with another command it fails with
  `ReusedId`.

## Configuration (environment only)

[`src/pilot/config.gleam`](src/pilot/config.gleam):

| Variable | Default | Notes |
| --- | --- | --- |
| `SHIRE_SOCKET` | unset | Unix socket directory; overrides `PGHOST` |
| `PGHOST` | `localhost` | A host not starting with `/` uses verified TLS |
| `PGPORT` | `5432` | 1..65535 |
| `PGDATABASE` | `postgres` | One installation per database |
| `PGUSER` | `shire_test` | |
| `PGPASSWORD` | unset | Optional; never printed |
| `PILOT_POOL_SIZE` | `8` | 1..100 |
| `PILOT_POLL_MS` | `200` | Delivery worker idle poll, 1..60000 |

The schema is always `casedesk`, because the migrations and queries name it.
A second installation needs a second database.

## Roles

Run `migrate`, `rollback` and `erase` as the schema owner. The owner creates the
schema, and Cigogne's table `public._migrations`; a role that owns the
database can do both:

```sql
CREATE ROLE desk_owner LOGIN;
CREATE ROLE desk_app LOGIN;
CREATE DATABASE casedesk OWNER desk_owner;
```

`serve`, `submit`, `inspect`, `resume` and `compare` run as a restricted role. After
the first `migrate`, the owner grants it:

```sql
GRANT USAGE ON SCHEMA casedesk TO desk_app;
GRANT SELECT ON casedesk.shire_engine_1, casedesk.shire_revision_1, casedesk.shire_erased TO desk_app;
GRANT SELECT, INSERT ON casedesk.shire_journal, casedesk.shire_deployment, casedesk.shire_links TO desk_app;
GRANT SELECT, INSERT, UPDATE ON casedesk.shire_instances, casedesk.shire_formats, casedesk.shire_obligations TO desk_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON casedesk.shire_pending TO desk_app;
GRANT SELECT, INSERT, UPDATE ON casedesk.cases TO desk_app;
```

- The two views say which engine and which release the schema is at. Every
  transaction reads them. A release renames `shire_revision_1`, and the grant
  stays on the renamed view.
- `shire_formats` is written when a program opens the store at a release whose
  message formats are not recorded yet. `migrate` records them as the owner,
  but after a `rollback` the older program records its own as `desk_app`.
- A release that adds a table needs a grant on it before its programs start.

## Commands (run from `pilot/`)

```sh
export SHIRE_SOCKET=/path/to/socket/dir   # port 5432, database postgres, user shire_test

gleam run -- smoke memory                  # no database needed
gleam run -- smoke                         # memory, then PostgreSQL in database postgres_smoke
gleam run -- migrate                       # apply the migrations, then verify
gleam run -- submit req-1 open case-42 60000
gleam run -- submit req-1 open case-42 60000   # same output: the recorded outcome
gleam run -- submit req-2 extend case-42 30000
gleam run -- inspect case-42               # the case, then backlog and quarantine
gleam run -- serve 5                       # run the worker for 5 s, then stop
gleam run -- serve                         # run until SIGTERM
gleam run -- submit req-3 resolve case-42
gleam run -- inspect                       # backlog and quarantine only
gleam run -- resume work:4f…               # deliver a quarantined item again
gleam run -- resume-all 'storage 42501'    # all that were paused for this reason
gleam run -- erase case-42                 # a resolved case, as the owner
gleam run -- compare                       # what differs between program and database
gleam run -- rollback                      # undo the last migration
```

`submit` prints `accepted due_ms=<n>`, `accepted`, or `refused <reason>`,
followed by `request=<id>`. `inspect` prints `case <id> status=… revision=…
due_ms=…`, then `backlog pending=… due=… quarantined=… oldest_due_ms=…`,
then one line per quarantined item. The case comes from the application's own
query, the rest from Shire.

`resume` prints `resumed id=…`, and fails if no item is paused under that ID.
`resume-all` takes a reason as `inspect` prints it, and prints `resumed
items=<n>`.
`erase` runs as the owner. It removes the row of a resolved case and then what
Shire keeps of it, and prints `erased receipts=<n>`; again it prints 0. It fails
on a case that is not resolved, and names what still waits. The request IDs of
an erased case answer `Erased`. The case ID may name a person; the request IDs
must not. The pilot sends nothing to another context, so it has no command for
`runtime.send_again`.

`migrate` applies each file that the database does not have, in a transaction
of its own, and then opens the store, so it fails if the program and its files
are not of one release. Running it again changes nothing. `rollback` undoes
the last applied file. `compare` prints a line `differs …` for each
[difference](../OPERATIONS.md#comparing-code-with-a-database), then `decided <n>
turns again`. It fails on every difference except another revision.

Exit status is `0` on success, including business refusals, and `1` on
faults, configuration errors and usage errors.

`smoke memory` runs every rule on a memory store with a logical clock:
idempotent repeat, a reused id, a duplicate case, a timer fetched before an
extension (then `Obsolete`), a stale timer, escalation, resolve disarming
the timer, and invalid durations.

`smoke` then uses the database `<PGDATABASE>_smoke`, which must exist, so it
never touches the cases of an installation. It migrates twice,
opens case A with a 300 ms SLA and repeats the request, opens case B and
extends it by ten minutes, submits a stale deadline for B directly, opens
and resolves case C, starts the same supervision tree as `serve`, waits for
A to escalate, stops, checks that B and C are unchanged, replays the first
request and checks that nothing is quarantined. Case ids are unique per run,
so it can run again against the same database. Both parts load each state
again after it is saved (`runtime.checked`).

## Service lifecycle

`serve` starts a rest-for-one supervisor with the observer, the `pog` pool and
then the delivery worker. The worker's start function opens and validates the store,
so every restart re-checks the schema. The supervisor tolerates five
restarts in 30 seconds. On SIGTERM, or after `serve <seconds>`, the CLI stops
the supervisor: the worker finishes its current delivery within its
ten-second shutdown timeout, then the pool closes. If the whole stop takes
more than 30 seconds the command exits with `1`. Pending deadlines stay in
PostgreSQL for the next instance.

The observer of the store prints `delivered id=… to=… late_ms=… ending=…` for
each delivery, `delayed id=… to=… fault=…` for each failed attempt, and
`store unavailable fault=…` when polling fails. No line holds a command or an
answer. A delivery that keeps failing is quarantined: `paused id=…` is printed
and `inspect` lists it with a reason. Repair the cause, then `resume` it (see
[OPERATIONS.md](../OPERATIONS.md#quarantine-and-repair)).

## Install, release and roll back

An Erlang shipment is the whole program with its migrations. The host needs
Erlang, and no Gleam project:

```sh
gleam export erlang-shipment
build/erlang-shipment/entrypoint.sh run migrate
build/erlang-shipment/entrypoint.sh run serve
```

Arguments after `run` reach the CLI unchanged. Configuration is the same
environment variables.

**To install**, create the roles and the database, run `migrate` as the owner,
grant, then start `serve` as the application role.

**To release**, keep the older package: a rollback starts it again. With `new`
and `old` for the two packages' `entrypoint.sh`:

1. Run `new run compare` as the application role. If it fails, the new program
   lost a format of the pending work, or decides by another rule under the same
   number: do not go on.
2. Run `new run migrate` as the owner. It waits for turns in flight. If a file
   cannot get a lock within two seconds it fails whole; run `migrate` again.
3. Start `new run serve` and stop the old one.

If the release raises the revision (`context.revision` in `casedesk.gleam`),
the old program is refused from step 2 on:

- `submit` and `inspect` exit with `1` and `the schema casedesk is missing or
  at another release than this program`.
- A running `serve` stays up and prints `store unavailable
  fault=SchemaChanged`. It tries again after pauses that double, up to 30
  seconds.
- Nothing it refused is recorded, so send the same request ids to the new
  program. Deadlines wait in PostgreSQL.
- An old `migrate` is refused too, because it lacks the newer file.

**To roll back**, use the newer package, because only it holds the file to
undo:

1. Stop `new run serve`.
2. Run `old run compare` as the application role, for work the new program
   queued.
3. Run `new run rollback` as the owner. It undoes one file; repeat it for a
   release of several.
4. Start `old run serve`. One that kept running serves again by itself, after
   its pause.

Receipts, cases and deadlines of the newer program stay, and the older one
answers a repeated request id from them. What a release's own tables held is
kept only if its file copies it back.

Rolling back the first release removes the case desk. Its file refuses while
`casedesk.cases` holds a case.

**Back up** the whole database. `public._migrations` is outside the schema, and
without it `migrate` starts from the first file and fails on the tables that
exist ([OPERATIONS.md](../OPERATIONS.md), "Backup and restore").

**To write a release**, run `gleam run -m shire/migration -- casedesk 2` in this
folder, add its changes under the marked lines, and set `context.revision(2)`.
`gleam run -m shire/migration -- check` checks the files.

## What the gate checks

The pilot section of [`scripts/check`](../scripts/check) checks formatting and
builds with warnings as errors. It creates the roles and databases and runs
`smoke` as `desk_owner`. It exports an Erlang shipment and, with it, runs
`migrate`, `rollback` until nothing is applied, and `migrate` again, then
applies the grants above. As `desk_app` it then:

1. submits `open test-case 100` twice under one request id and expects
   identical `accepted` output;
2. runs `serve 1` and expects `inspect test-case` to show
   `status=escalated revision=2`;
3. resolves the case;
4. starts `serve 15`, sends SIGTERM once it prints `serving`, and expects
   `stopping (SIGTERM)` and `stopped` in its output;
5. expects `inspect test-case` to show `status=resolved revision=3`;
6. takes a right away, so that a deadline is quarantined, gives it back, resumes
   the item and expects its delivery;
7. erases that case as `desk_owner` once it is resolved, and expects its first
   request ID to answer `Erased`.

It then makes the package of a next release: a copy of the shipment with
revision 2 compiled into it and the file that `shire/migration` writes. While
an older `serve` runs, it:

1. expects the new program to be refused before its `migrate`;
2. migrates, and expects the running `serve`, a new `submit` and an old
   `migrate` to be refused;
3. sends the refused request id to the new program, which accepts it, and
   opens a case with a deadline;
4. rolls back, and expects the new program to be refused, the old one to
   answer that request id, and the `serve` that ran throughout to deliver the
   deadline;
5. expects a rollback of the first release to be refused while cases exist.

[`scripts/rehearsal`](../scripts/rehearsal) runs beside it. It makes copies of
the pilot with one change each and lets old and new code take turns on one
database, through [`test/rehearsal.gleam`](test/rehearsal.gleam).
[OPERATIONS.md](../OPERATIONS.md#rehearsing-a-release-in-ci) has the steps and
what stops each change.
