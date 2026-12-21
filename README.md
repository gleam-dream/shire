# Folio

Folio is a Gleam library for back-office systems on the BEAM and PostgreSQL.
An application is a set of isolated contexts. Each context owns its tables
and a set of workflows. Each workflow is a deterministic state machine: a
pure decision over typed state and facts. One decision is a turn. A turn
runs in one serializable PostgreSQL transaction that commits its row
changes, its receipt, the work it queues and its deadlines together, or
nothing.

The tables, their migrations and their queries are the application's. A
workflow reaches them through a port: `load` reads its state and facts,
`save` writes the state that was decided.

The same rules also run on an immutable in-memory store, for tests and
deterministic simulation.

Folio is pre-1.0. [RELEASE.md](RELEASE.md) lists what is done and what is
missing. [DESIGN.md](DESIGN.md) states the guarantees and their limits.

## Four modules

| Module | Concept |
| --- | --- |
| [`folio/context`](src/folio/context.gleam) | A named, isolated scope. On PostgreSQL it is one schema. `context.rooted` gives every workflow a common root key; `context.new` has none. `context.revision` names the release of its tables, `context.workflow` registers a workflow, and `context.build` seals the context into a `Definition` or returns a `Problem`. |
| [`folio/workflow`](src/folio/workflow.gleam) | A typed address: `at` for the context's root, `under` for a part under a root, and `apart` for instances with an identity of their own, independent of the root even in a rooted context. `define` binds an address to its port and its `decide`, `evolve` and `react` callbacks and returns a `Workflow` for `context.workflow`; `decide` returns a `Decision`: `Accept`, `Owe` or `Refuse`. Effects are `send`, `arm` and `disarm` inside the context, and `outlet` with `publish` toward other systems. |
| [`folio/port`](src/folio/port.gleam) | How one workflow reaches its data: `port.postgres(load:, save:)` or `port.memory(load:, save:)`. `rows`, `optional`, `one` and `wrote` check a query's result; `bigint` and `integer` check a number's range. `recorded` keeps the evidence for replay. |
| [`folio/runtime`](src/folio/runtime.gleam) | `memory`, its value `data` and its clock `at`, `open`, `checked` (for tests), `submit` (which returns an `Outcome`), `ready`, `deliver` (which returns what the delivery recorded), `audit`, `audit_delivery`, `replay`, `now`; the supervised delivery worker (`start`, `supervised`, `stop`); outlet `connect`; operations (`backlog`, `quarantined`, `resume`, `prune_traces`). |

[`folio/migration`](src/folio/migration.gleam) writes a context's migration
files. Declaring an address registers it: `at`, `under`, `apart` and `outlet`
take the context's builder and return it with the address added, beside the
address. `context.build` refuses an address with no workflow.

[`folio/codec`](src/folio/codec.gleam) gives wire formats, built from its
combinators or, when they cannot express an encoding, `custom` and `map`.
[`folio/error`](src/folio/error.gleam) gives the faults, and
[`folio/simulation`](src/folio/simulation.gleam) schedules memory stores.

Ports replace the tables that `folio/storage`, `folio/data` and
`folio/columns` declare, with `runtime.migrate`, `runtime.inspect` and
`context.invariant`. Those are still here, and will go.

## Install

There is no Hex package. Use a path or Git dependency in `gleam.toml`:

```toml
[dependencies]
folio = { path = "../folio" }
# or: folio = { git = "<repository URL>", ref = "<commit>" }

[dev-dependencies]
cigogne = "5.0.6"   # applies the migrations
squirrel = "4.7.0"  # generates the queries' code
```

Folio needs Gleam 1.19 or later, Erlang/OTP and PostgreSQL. The gate uses
Gleam 1.19.2, OTP 29 and PostgreSQL 17.11. Folio is an OTP application
(`folio_app`), which Gleam starts before your `main`.

No license has been chosen. The repository has no license file.

## A first example

A library lends books. A member must exist, and a loan becomes late at its
due time. [`examples/src/loans.gleam`](examples/src/loans.gleam) is the whole
context, and [`doc_readme.gleam`](examples/src/doc_readme.gleam) runs it on
both stores.

### The rules

```gleam
pub type Command {
  Lend(book: String, member: String, due: Int)
  Return(book: String)
  Overdue(book: String)
}

pub type Loan {
  Loan(member: String, due: Int, late: Bool)
}

/// The fact: what a new loan must know about its member.
pub type Member {
  Unread
  Unknown
  Known
}

/// `react` sees no command, so the change names the book.
pub type Change {
  Change(book: String, loan: Option(Loan))
}

pub type LoanPort(mode) =
  Port(mode, Command, Option(Loan), Member, Change)

pub type Loans(mode) {
  Loans(
    definition: context.Definition(mode),
    loan: Address(Command, Nil, String),
  )
}

pub fn new(port: LoanPort(mode)) -> Result(Loans(mode), context.Problem) {
  let ctx = context.rooted("loans", codec.text) |> context.revision(1)
  let #(ctx, loan) =
    workflow.at(
      ctx,
      "loan",
      key: fn(c: Command) { c.book },
      command: codec.initial("loan", command()),
      answer: codec.initial("loan answer", codec.unit),
      refusal: codec.initial("loan refusal", codec.text),
    )
  let lending =
    workflow.define(
      loan,
      port,
      decide: fn(loan, member, command, now) {
        case command, loan, member {
          Lend(due:, ..), None, Known if due <= now -> Refuse("due in the past")
          Lend(book, member, due), None, Known ->
            Accept(Nil, Change(book, Some(Loan(member, due, late: False))))
          Lend(..), None, _ -> Refuse("unknown member")
          Lend(..), Some(_), _ -> Refuse("already lent")
          Return(book), Some(_), _ -> Accept(Nil, Change(book, None))
          Overdue(book), Some(loan), _ ->
            Accept(Nil, Change(book, Some(Loan(..loan, late: True))))
          Return(_), None, _ | Overdue(_), None, _ -> Refuse("not lent")
        }
      },
      evolve: fn(_, change: Change) { change.loan },
      react: fn(after, change: Change, _now) {
        case after {
          Some(Loan(late: True, ..)) -> []
          Some(Loan(due:, ..)) -> [
            workflow.arm(loan, Overdue(change.book), slot: "due", due:),
          ]
          None -> [workflow.disarm("due")]
        }
      },
    )
  use definition <- result.map(
    ctx |> context.workflow(lending) |> context.build,
  )
  Loans(definition, loan)
}
```

`decide(state, facts, command, now)` returns `Accept(answer, change)`,
`Owe(change)` or `Refuse(reason)`. Only `Accept` and `Owe` run
`evolve(state, change)` and then `react(next, change, now)`, which returns
effects. None of them sees a database. The **state** is what this workflow
changes, here the loan; the **facts** are what it only reads, here the
member. `mode` says which backend a value is for: `new` is written once and
takes the port of either.

`context.revision(1)` names the release of the tables this code is written
for. `command()` is the command's codec; `codec.initial` lets a codec change
in a later release.

### The tables

Folio writes two migration files, one with its own four tables and one for the
first release, and [Cigogne](https://hex.pm/packages/cigogne) applies them:

```sh
gleam run -m folio/migration -- loans
gleam run -m folio/migration -- loans 1
```

Your tables go into the second, under its marked lines:

```sql
--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
ALTER VIEW "loans".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
CREATE TABLE loans.members (id text PRIMARY KEY);
CREATE TABLE loans.loans (
  book text PRIMARY KEY,
  member text NOT NULL REFERENCES loans.members (id),
  due bigint NOT NULL,
  late boolean NOT NULL
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
ALTER VIEW "loans".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DROP TABLE loans.loans, loans.members;
--- migration:end
```

### The port

Each query is a file, such as `src/loans/sql/loan.sql`, from which
[Squirrel](https://hex.pm/packages/squirrel) generates a typed function:

```sql
SELECT member, due, late FROM loans.loans WHERE book = $1
```

`load` and `save` get the turn's own connection:

```gleam
pub fn postgres() -> LoanPort(Postgres) {
  port.postgres(load:, save:)
}

fn load(
  db: pog.Connection,
  c: Command,
) -> Result(#(Option(Loan), Member), Failure) {
  use row <- result.try(port.optional(sql.loan(db, c.book)))
  let loan = option.map(row, fn(r) { Loan(r.member, r.due, r.late) })
  case c {
    Lend(member:, ..) -> {
      use member <- result.map(port.one(sql.member_exists(db, member)))
      case member.found {
        True -> #(loan, Known)
        False -> #(loan, Unknown)
      }
    }
    Return(_) | Overdue(_) -> Ok(#(loan, Unread))
  }
}

fn save(
  db: pog.Connection,
  s: Step(Command, Option(Loan), Change),
) -> Result(Nil, Failure) {
  case s.after {
    Some(Loan(member, due, late)) -> {
      use due <- result.try(port.bigint(due))
      port.wrote(sql.put_loan(db, s.command.book, member, due, late), rows: 1)
    }
    None -> port.wrote(sql.remove_loan(db, s.command.book), rows: 1)
  }
}
```

`save` cannot refuse: `decide` refuses, from what `load` returned. The foreign
key stands behind that decision. The rules for a port's author are at the top
of [`folio/port`](src/folio/port.gleam). Two are easy to miss: pass every
integer through `port.bigint`, because the driver silently wraps one that does
not fit, and let `load` read every row that `decide` relies on.

### In memory

A test or a simulation can run the same rules over a value of your own. That
takes a second port; an application that tests on PostgreSQL alone needs only
the first.

```gleam
pub type Shelves {
  Shelves(members: Set(String), loans: Dict(String, Loan))
}

pub fn memory() -> LoanPort(Memory(Shelves)) {
  port.memory(
    load: fn(db: Shelves, c: Command) {
      let member = case c {
        Lend(member:, ..) ->
          case set.contains(db.members, member) {
            True -> Known
            False -> Unknown
          }
        Return(_) | Overdue(_) -> Unread
      }
      #(dict.get(db.loans, c.book) |> option.from_result, member)
    },
    save: fn(db, s) {
      let loans = case s.after {
        Some(loan) -> dict.insert(db.loans, s.command.book, loan)
        None -> dict.delete(db.loans, s.command.book)
      }
      Shelves(..db, loans:)
    },
  )
}
```

Each call returns a new immutable store, `runtime.at` moves its clock, and
`runtime.data` returns the value. `runtime.checked` loads again after each
save and faults unless the state is the evolved one; use it in every test:

```gleam
let assert Ok(app) = loans.new(loans.memory())
let shelves = Shelves(members: set.from_list(["ana"]), loans: dict.new())
let s = runtime.checked(runtime.memory(app.definition, shelves))
let assert Ok(#(s, runtime.Refused("unknown member"))) =
  runtime.submit(s, "zero", app.loan, Lend("emma", "bob", due: 10))
let assert Ok(#(s, runtime.Accepted(Nil))) =
  runtime.submit(s, "first", app.loan, Lend("emma", "ana", due: 10))
let assert Ok(#(s, runtime.Refused("already lent"))) =
  runtime.submit(s, "second", app.loan, Lend("emma", "ana", due: 10))
// The same ID and command returns the recorded outcome.
let assert Ok(#(s, runtime.Accepted(Nil))) =
  runtime.submit(s, "first", app.loan, Lend("emma", "ana", due: 10))
// A memory store's clock starts at 0 and only moves forward.
let assert Ok(s) = runtime.at(s, 9)
let assert Ok([]) = runtime.ready(s, 10)
let assert Ok(s) = runtime.at(s, 10)
let assert Ok([due]) = runtime.ready(s, 10)
// A delivery returns what its turn recorded, as encoded text.
let assert Ok(#(s, runtime.Recorded("loan", runtime.Accepted(_)))) =
  runtime.deliver(s, due)
let assert Ok(Loan("ana", 10, late: True)) =
  dict.get(runtime.data(s).loans, "emma")
let assert Ok(#(s, runtime.Accepted(Nil))) =
  runtime.submit(s, "back", app.loan, Return("emma"))
let assert True = dict.is_empty(runtime.data(s).loans)
```

### On PostgreSQL

The application owns a supervised `pog` pool and passes its registered name.
`open` checks Folio's tables and the revision, and runs no DDL. The database
stamps each turn with its own clock, in Unix milliseconds, so no call takes a
time. `start` runs a supervised delivery worker, which here marks the loan
late:

```gleam
pub fn postgres(pool: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = loans.new(loans.postgres())
  // Checks Folio's tables and the revision, and runs no DDL.
  let assert Ok(store) = runtime.open(app.definition, pool)
  let db = pog.named_connection(pool)
  let assert Ok(_) = sql.add_member(db, "ana")
  let assert Ok(started) = runtime.start(store, 50)
  // The database stamps each turn with its own clock.
  let assert Ok(now) = runtime.now(store)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(store, "first", app.loan, Lend("emma", "ana", now + 1000))
  let late = fn() {
    let assert Ok(pog.Returned(rows: [loan], ..)) = sql.loan(db, "emma")
    loan.late
  }
  let delivered = wait(late, 500)
  let assert Ok(Nil) = runtime.stop(started.data)
  let assert True = delivered
  Nil
}
```

The `let assert` lines keep the example short. A service handles each
outcome and fault; [DESIGN.md](DESIGN.md#where-errors-are-caught) lists
them with what the caller should do. [OPERATIONS.md](OPERATIONS.md) shows
where the worker goes in an OTP tree and which grants the application role
needs. [STORAGE.md](STORAGE.md) covers rules over many rows, releases and
testing.

## Where to go next

| Read | For |
| --- | --- |
| [DESIGN.md](DESIGN.md) | Transaction guarantees, the safety boundary, errors, isolation, migrations, delivery, known limitations |
| [STORAGE.md](STORAGE.md) | Ports in depth: a shared total, releases, changed formats, backup, testing |
| [MAPPINGS.md](MAPPINGS.md) | The declared tables that ports replace |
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
| `loans.gleam`, `quickstart.gleam` | The example above; the smallest context, in memory |
| `bank.gleam`, `booking.gleam`, `roster.gleam`, `links.gleam`, `payout.gleam` | Shared rows, a missing row that two turns read, write skew, deferred references, lost replies |
| `faults.gleam`, `network.gleam`, `stress.gleam`, `worker.gleam` | Forced races, killed sessions and holders, two VMs |
| `overhead.gleam`, `sustained.gleam` | Measurements; run with `scripts/bench <module>` |

Each scenario runs in a database of its own, a copy of one that holds what
`examples/priv/migrations` makes.
[`installed.gleam`](examples/src/installed.gleam) says how, and what a new
example needs.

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
