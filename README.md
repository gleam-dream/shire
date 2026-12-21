# Folio

Folio is a Gleam library for back-office systems on the BEAM and PostgreSQL.
An application is a set of isolated contexts. Each context owns its tables
and a set of workflows. Each workflow is a deterministic state machine: a
pure decision over typed state and facts. One decision is a turn. A turn
runs in one serializable PostgreSQL transaction that commits its row
changes, its receipt, the work it queues and its deadlines together, or
nothing.

The same definition also runs on an immutable in-memory store, for tests
and deterministic simulation.

Folio is pre-1.0. [RELEASE.md](RELEASE.md) lists what is done and what is
missing. [DESIGN.md](DESIGN.md) states the guarantees and their limits.

## Five modules

| Module | Concept |
| --- | --- |
| [`folio/context`](src/folio/context.gleam) | A named, isolated scope. On PostgreSQL it is one schema. `context.rooted` gives every workflow a common root key; `context.new` has none. `context.workflow` registers a workflow, `context.invariant` a rule over shared rows, and `context.build` seals the context into a `Definition` or returns a `Problem`. |
| [`folio/workflow`](src/folio/workflow.gleam) | A typed address: `at` for the context's root, `under` for a part under a root, and `apart` for instances with an identity of their own, independent of the root even in a rooted context. `define` binds an address to its storage and its `decide`, `evolve` and `react` callbacks and returns a `Workflow` for `context.workflow`; `decide` returns a `Decision`: `Accept`, `Owe` or `Refuse`. Effects are `send`, `arm` and `disarm` inside the context, and `outlet` with `publish` toward other systems. |
| [`folio/storage`](src/folio/storage.gleam) | Tables owned by the context: keyed `table`, named-column `records`, `children` grouped under a records parent, `groups` and `references`. A table's type carries its kind, so a group or the wrong kind of table cannot be a parent. A `Mapping` binds a decision to rows: `value`, `rows` or `document`. |
| [`folio/data`](src/folio/data.gleam) | Reads and writes inside a turn: `get`, `protect`, `all`, `within` a group, `reader`, `put`, `remove`, and the cells of a group. |
| [`folio/runtime`](src/folio/runtime.gleam) | `memory` and its clock `at`, `migrate`, `open`, `submit` (which returns an `Outcome`), `inspect`, `ready`, `deliver` (which returns what the delivery recorded), `audit`, `audit_delivery`, `replay`, `now`; the supervised delivery worker (`start`, `supervised`, `stop`); outlet `connect`; operations (`backlog`, `quarantined`, `resume`, `prune_traces`). |

Declaring a table or an address registers it: each declaration takes the
context's builder and returns it with the declaration added, beside the
table or address. `context.build` refuses an address with no workflow.
The compiler rejects using that pair as a table or address, but not taking
it apart and dropping the builder (`let #(_, t) = …`): a table declared on
a dropped builder is refused at run time with `Mismatch`, and a workflow,
parent or guard declared on one is refused by `context.build`.

[`folio/codec`](src/folio/codec.gleam) gives wire formats, built from its
combinators or, when they cannot express an encoding, `custom` and `map`.
[`folio/columns`](src/folio/columns.gleam) gives typed SQL columns and
[`folio/error`](src/folio/error.gleam) the faults.
[`folio/simulation`](src/folio/simulation.gleam) schedules memory stores.

## Install

There is no Hex package. Use a path or Git dependency in `gleam.toml`:

```toml
[dependencies]
folio = { path = "../folio" }
# or: folio = { git = "<repository URL>", ref = "<commit>" }
```

Folio needs Gleam 1.19 or later, Erlang/OTP and PostgreSQL. The gate uses
Gleam 1.19.2, OTP 29 and PostgreSQL 17.11. Folio is an OTP application
(`folio_app`), which Gleam starts before your `main`.

No license has been chosen. The repository has no license file.

## A first example

[`examples/src/doc_readme.gleam`](examples/src/doc_readme.gleam) is this
section as a runnable module. A request schedules one review for a key; a
deadline ten ticks later counts it. A second request for the same key is
refused.

```gleam
pub fn reminders(name: String) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, started) = storage.table(ctx, "started", codec.text, codec.boolean)
  let #(ctx, counts) = storage.table(ctx, "counts", codec.text, codec.integer)
  let #(ctx, remind) =
    workflow.at(
      ctx,
      "remind",
      key: fn(id) { id },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, start) =
    workflow.at(
      ctx,
      "start",
      key: fn(id) { id },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.text,
    )
  let scheduling =
    workflow.define(
      start,
      storage.value(started, fn(id) { id }, False),
      decide: fn(active, _facts, id, _now) {
        case active {
          True -> workflow.Refuse("already scheduled")
          False -> workflow.Accept(Nil, id)
        }
      },
      evolve: fn(_, _) { True },
      react: fn(_, id, now) {
        [workflow.arm(remind, id, slot: "review", due: now + 10)]
      },
    )
  let reminding =
    workflow.define(
      remind,
      storage.value(counts, fn(id) { id }, 0),
      decide: fn(n, _facts, _id, _now) { workflow.Accept(n + 1, 1) },
      evolve: fn(n, delta) { n + delta },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(scheduling)
    |> context.workflow(reminding)
    |> context.build
  #(definition, start, data.reader(counts))
}
```

`workflow.at(ctx, name, key:, command:, answer:, refusal:)` takes a
function from the command to the root key, then the codecs of the command,
the accepted answer and the refusal, and returns the builder with the
address registered. `decide(state, facts, command, now)`
returns `Accept(answer, change)`, `Owe(change)` or `Refuse(reason)`. Only
`Accept` and `Owe` run `evolve(state, change)` and then
`react(next, change, now)`, which returns effects. `react` does not receive
the command, so here the change carries the key.

In memory, each call returns a new immutable store, and `runtime.at` moves
its clock:

```gleam
let s = runtime.memory(definition, Nil)
let assert Ok(#(s, runtime.Accepted(Nil))) =
  runtime.submit(s, "first", start, "one")
let assert Ok(#(s, runtime.Refused("already scheduled"))) =
  runtime.submit(s, "second", start, "one")
// The same ID and command returns the recorded outcome.
let assert Ok(#(s, runtime.Accepted(Nil))) =
  runtime.submit(s, "first", start, "one")
// A memory store's clock starts at 0 and only moves forward.
let assert Ok(s) = runtime.at(s, 9)
let assert Ok([]) = runtime.ready(s, 10)
let assert Ok(s) = runtime.at(s, 10)
let assert Ok([due]) = runtime.ready(s, 10)
// A delivery returns what its turn recorded, as encoded text.
let assert Ok(#(s, runtime.Recorded("remind", runtime.Accepted("1")))) =
  runtime.deliver(s, due)
let assert Ok(Some(1)) = runtime.inspect(s, count("one"))
```

On PostgreSQL, the application owns a supervised `pog` pool and passes its
registered name. `migrate` is a deployment step under the schema owner.
`open` checks the live schema and runs no DDL. The database stamps each
turn with its own clock, in Unix milliseconds, so no call takes a time.
`start` runs a supervised delivery worker:

```gleam
pub fn postgres(pool: process.Name(pog.Message)) -> Nil {
  let #(definition, start, count) = reminders("doc_readme")
  // Deployment step, under the schema owner.
  let assert Ok(Nil) = runtime.migrate(definition, pool)
  // Application start: checks the live schema, runs no DDL.
  let assert Ok(store) = runtime.open(definition, pool)
  let assert Ok(started) = runtime.start(store, 50)
  // The database stamps each turn with its own clock.
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(store, "first", start, "one")
  let delivered =
    wait(fn() { runtime.inspect(store, count("one")) == Ok(Some(1)) }, 200)
  let assert Ok(Nil) = runtime.stop(started.data)
  let assert True = delivered
  Nil
}
```

The `let assert` lines keep the example short. A service handles each
outcome and fault; [DESIGN.md](DESIGN.md#where-errors-are-caught) lists
them with what the caller should do. [OPERATIONS.md](OPERATIONS.md) shows
where the worker goes in an OTP tree and which grants the application role
needs.

## Where to go next

| Read | For |
| --- | --- |
| [DESIGN.md](DESIGN.md) | Transaction guarantees, the safety boundary, errors, isolation, migrations, delivery, known limitations |
| [MAPPINGS.md](MAPPINGS.md) | Typed state over named columns, keyed values and JSON documents |
| [OPERATIONS.md](OPERATIONS.md) | Deployment, database roles, supervision, monitoring, quarantine, retention, backup, version changes |
| [RESULTS.md](RESULTS.md) | What the local gate verifies, and one-machine measurements |
| [RELEASE.md](RELEASE.md) | Status by area and what 1.0 still needs |
| [PROPOSALS.md](PROPOSALS.md) | API changes under evaluation |
| [pilot/](pilot/README.md) | A deployable command-line consumer with two workflows over one table |
| [consumers/ledger/](consumers/ledger/FRICTION.md) | A receivables ledger and a report on where the API was hard to use |

Scenarios in [`examples/src/`](examples/src/):

| Module | Shows |
| --- | --- |
| `reminders.gleam` | The front-door modules: a deadline that resumes as a turn of its own |
| `deployment.gleam` | `migrate` then `open` under a restricted role; an additive second release beside old handles; the engine fence |
| `migrations.gleam` | Concurrent migrations; a migration that fails part way |
| `automatic.gleam`, `runtime_checks.gleam` | The supervised worker, quarantine, repair and resume |
| `supervision.gleam` | The admission manager under the `folio` application supervisor |
| `handoff.gleam` | An outlet to another context with a lost acknowledgement |
| `recovery.gleam` | Restore with pending work, versioned commands, trace pruning |
| `catalog_checks.gleam` | Catalog drift that `open` refuses |
| `billing.gleam` | One decision over named columns and documents |
| `bank.gleam`, `booking.gleam`, `roster.gleam`, `links.gleam`, `payout.gleam` | Shared rows, empty groups, write skew, deferred references, lost replies |
| `faults.gleam`, `network.gleam`, `stress.gleam`, `worker.gleam` | Forced races, killed sessions and holders, two VMs |
| `overhead.gleam`, `sustained.gleam` | Measurements; run with `scripts/bench <module>` |

The scenarios that need a ready store call `migrate` then `open` through
`examples/src/installed.gleam`.

## Verify locally

`gleam test` runs the unit tests. `scripts/check` is the full gate. It
checks formatting, builds with warnings as errors, runs the unit tests and
the compiler rejection probes (`scripts/rejections`), starts a disposable
PostgreSQL cluster, runs the migration files (`scripts/migrations`), the
examples, the pilot and the consumers, and deletes it. It needs a Git
checkout, whose history holds the older releases it installs, and a non-root
user, Bash, Gleam, Erlang/OTP, rebar3 and the PostgreSQL server tools; if
the tools are missing it re-runs itself in a pinned Nix shell. `scripts/qualify` runs the gate with an
upgrade from the pre-production commit over a million-row table after an
abrupt PostgreSQL stop, and 100,000 simulated roster schedules.
`scripts/bench <module>` runs one example module against its own disposable
cluster, and `scripts/generate <project>` writes the Gleam code of a project's
SQL files with Squirrel. None of these scripts touch an existing database.
