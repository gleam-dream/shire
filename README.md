# Shire

Shire is a Gleam library for back-office workflows on the BEAM and PostgreSQL:
work that takes days, has deadlines, and must not be done twice or half.

You write each workflow as a pure decision over typed state. Shire runs it as a
**turn**: one PostgreSQL transaction that commits the new state, the answer, the
work it queues and its deadlines together, or nothing. Sending the same request
twice returns the first answer.

The tables, their migrations and their queries are yours. A workflow reaches
them through a **port**: `load` reads its state, `save` writes what was decided.
The same rules also run in memory, for tests and simulation.

| Part | Is responsible for |
| --- | --- |
| A workflow, which you write | Pure decisions: whether to accept a command, the change, and what follows from it |
| The context, which you write | Rules that several workflows share, the ports, the constraints and the schema |
| Shire's runtime | Isolation, atomicity, retries, receipts, and the delivery of queued work |

**Shire trusts the SQL in your ports.** A `load` that leaves out a row a rule needs, or
a query that writes where it should read, is a mistake that Shire cannot prevent.
[DESIGN.md](DESIGN.md#what-shire-cannot-check) says what it does find, and what the
database can keep for you.

Shire is before 1.0: [RELEASE.md](RELEASE.md) says what is missing. It is under the
[Apache License 2.0](LICENSE).

## Install

There is no Hex package yet. Use a Git or a path dependency in `gleam.toml`:

```toml
[dependencies]
shire = { git = "https://github.com/gleam-dream/shire.git", ref = "<commit>" }
# or: shire = { path = "../shire" }
gleam_time = ">= 1.12.0 and < 2.0.0"  # `Timestamp` and `Duration`
pog = ">= 4.1.0 and < 4.2.0"          # the driver: the pool, and the generated queries
gleam_erlang = ">= 1.3.0 and < 2.0.0" # the pool's name
gleam_otp = ">= 1.3.0 and < 2.0.0"    # the supervisor of the pool and the worker

[dev-dependencies]
cigogne = "5.0.6"   # applies the migrations
squirrel = "4.7.0"  # generates the queries' code
```

It needs Gleam 1.19 or later, Erlang/OTP and PostgreSQL. The tests use Gleam
1.19.2, OTP 29 and PostgreSQL 17.11.

## A first example

A library lends books. A member must exist, and a loan becomes late at its
due time. [`examples/src/loans.gleam`](examples/src/loans.gleam) is the whole
context, and [`doc_readme.gleam`](examples/src/doc_readme.gleam) runs it on
both stores.

### The rules

```gleam
pub type Command {
  Lend(book: String, member: String, due: Timestamp)
  Return(book: String)
  /// Only the deadline sends it: nobody else can make a `Clock`.
  Overdue(book: String, by: Clock)
}

pub opaque type Clock {
  Clock
}

pub type Loan {
  Loan(member: String, due: Timestamp, late: Bool)
}

/// The fact: what a new loan must know about its member.
pub type Member {
  Unread
  Unknown
  Known
}

/// The state is the loan, or `None` while the book is in. A change is the loan
/// it becomes.
pub type LoanPort(mode) =
  Port(mode, Command, Option(Loan), Member, Option(Loan))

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
      command: codec.initial("loan", command()),
      key: fn(c) { c.book },
      answer: codec.initial("loan answer", codec.unit),
      refusal: codec.initial("loan refusal", codec.text),
    )
  let #(ctx, end) = workflow.deadline(ctx, "due", of: loan, to: loan)
  let lending =
    workflow.define(
      loan,
      port,
      decide: fn(loan, member, command, now) {
        case command, loan, member {
          Lend(member:, due:, ..), None, Known ->
            case timestamp.compare(due, now) {
              Gt -> Accept(Nil, Some(Loan(member, due, late: False)))
              Lt | Eq -> Refuse("due in the past")
            }
          Lend(..), None, _ -> Refuse("unknown member")
          Lend(..), Some(_), _ -> Refuse("already lent")
          Return(_), Some(_), _ -> Accept(Nil, None)
          Overdue(..), Some(loan), _ ->
            Accept(Nil, Some(Loan(..loan, late: True)))
          Return(_), None, _ | Overdue(..), None, _ -> Refuse("not lent")
        }
      },
      evolve: fn(_, next) { next },
      react: fn(step, _now) {
        case step.after {
          Some(Loan(late: True, ..)) -> []
          Some(Loan(due:, ..)) -> [
            workflow.arm(end, Overdue(step.command.book, Clock), due:),
          ]
          None -> [workflow.disarm(end)]
        }
      },
    )
  use definition <- result.map(
    ctx |> context.workflow(lending) |> context.build,
  )
  Loans(definition, loan)
}
```

- `decide(state, facts, command, now)` returns `Accept(answer, change)`,
  `Owe(change)` to answer later, or `Refuse(reason)`. The **state** is what this
  workflow changes, here the loan. The **facts** are what it only reads, here
  the member.
- `evolve(state, change)` returns the next state.
- `react(step, now)` returns the effects: work to send, a deadline to arm or
  disarm. The step holds the `command`, the state `before`, the `change` and
  the state `after`.

None of them sees a database. A refusal runs neither `evolve` nor `react`.

Whoever has an address can submit any command that its codec takes. So only
Shire's delivery should be able to say that a loan is overdue. `Clock` is opaque:
another module that writes `Overdue("emma", Clock)` does not compile. The codec
stores only the book and puts the `Clock` back when the deadline is delivered.

`mode` says which backend a value is for, so `new` is written once and takes the
port of either. `context.revision(1)` names the release of the tables that this
code is written for. `command()` is the command's codec, and `codec.initial`
lets a codec change in a later release.

A book and a member are both a `String` here, and a `key` that returned the
member would compile. Where a command holds several IDs, give each kind a type
of its own ([`ids.gleam`](examples/src/ids.gleam)):

```gleam
pub type BookId {
  BookId(String)
}

pub type MemberId {
  MemberId(String)
}

pub type Reserve {
  Reserve(member: MemberId, book: BookId)
}

fn book_id() -> Codec(BookId) {
  codec.map(
    codec.text,
    format: "book-id",
    into: fn(id) {
      let BookId(text) = id
      text
    },
    from: fn(text) { Ok(BookId(text)) },
  )
}
```

```gleam
let ctx = context.rooted("shelf", book_id())
let #(ctx, desk) =
  workflow.at(
    ctx,
    "reserve",
    command: reserve(),
    key: fn(c) { c.book },
    answer: codec.unit,
    refusal: member_id(),
  )
```

With `c.member` as the key this does not compile: a `BookId` was expected.

### The tables

Shire writes the migration files: one with its own eight tables, and one for
your first release.

```sh
gleam run -m shire/migration -- loans
gleam run -m shire/migration -- loans 1
```

Your tables go into the last, under its marked lines:

```sql
--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "loans".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
CREATE TABLE loans.members (id text PRIMARY KEY);
CREATE TABLE loans.loans (
  book text PRIMARY KEY,
  member text NOT NULL REFERENCES loans.members (id),
  due timestamp NOT NULL,
  late boolean NOT NULL
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "loans".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE loans.loans, loans.members;
--- migration:end
```

[Cigogne](https://hex.pm/packages/cigogne) applies them to the database that
`DATABASE_URL` names, `postgres://user:password@host:5432/database`:
`gleam run -m cigogne all`.

### The port

Each query is a file, such as `src/loans/sql/loan.sql`, from which
[Squirrel](https://hex.pm/packages/squirrel) generates a typed function. It asks a
database for the types, so apply the migrations first and give it the same
`DATABASE_URL`: `gleam run -m squirrel`.

```sql
SELECT member, due, late FROM loans.loans WHERE book = $1
```

`load` and `save` get a handle on the turn's own transaction. They hand it one
query at a time, and with it say how many rows they expect. `load` can only
read:

```gleam
pub fn postgres() -> LoanPort(Postgres) {
  port.postgres(load:, save:)
}

fn load(
  db: Db(Reading),
  c: Command,
) -> Result(#(Option(Loan), Member), Failure) {
  use row <- result.try(port.optional(db, sql.loan(_, c.book)))
  let loan = option.map(row, fn(r) { Loan(r.member, r.due, r.late) })
  case c {
    Lend(member:, ..) -> {
      use member <- result.map(port.one(db, sql.member_exists(_, member)))
      case member.found {
        True -> #(loan, Known)
        False -> #(loan, Unknown)
      }
    }
    Return(_) | Overdue(..) -> Ok(#(loan, Unread))
  }
}

fn save(
  db: Db(Writing),
  s: Step(Command, Option(Loan), Option(Loan)),
) -> Result(Nil, Failure) {
  case s.after {
    Some(Loan(member, due, late)) ->
      port.wrote(
        db,
        sql.put_loan(_, s.command.book, member, due, late),
        rows: 1,
      )
    None -> port.wrote(db, sql.remove_loan(_, s.command.book), rows: 1)
  }
}
```

`save` cannot refuse: `decide` refuses, from what `load` returned. The foreign
key stands behind that decision. The first query that fails ends the turn, and
nothing is sent after it. The rules for a port's author are at the top of
[`shire/port`](src/shire/port.gleam). One is easy to miss: let `load` read
every row that `decide` relies on.

**An integer that does not fit its column ends the turn.** The driver alone
would store another number. Shire changes this for the whole node: every `pog`
pool that starts after the application `shire` refuses such an integer, also a
pool that Shire never uses.

A `timestamp` column holds UTC to the microsecond. `now` has whole milliseconds,
but a time from elsewhere can be finer: cut it before `evolve` keeps it.

### In memory

A test or a simulation can run the same rules over a value of your own. That
takes a second port, and [`shire/conformance`](STORAGE.md#one-list-of-commands-both-stores)
finds where the two differ. An application that tests on PostgreSQL alone needs
only the first.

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
        Return(_) | Overdue(..) -> Unread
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

Each call returns a new store, `runtime.at` moves its clock, and `runtime.data`
returns the value. `runtime.checked` loads again after each save and faults
unless the state is the evolved one. It also runs each rule twice, and faults if the
second run gives something else. Use it in every test:

```gleam
let assert Ok(app) = loans.new(loans.memory())
let shelves = Shelves(members: set.from_list(["ana"]), loans: dict.new())
let s = runtime.checked(runtime.memory(app.definition, shelves))
let day = fn(n) {
  timestamp.add(timestamp.unix_epoch, duration.hours(24 * n))
}
let assert Ok(#(s, runtime.Refused("unknown member"))) =
  runtime.submit(s, "zero", app.loan, Lend("emma", "bob", due: day(10)))
let assert Ok(#(s, runtime.Accepted(Nil))) =
  runtime.submit(s, "first", app.loan, Lend("emma", "ana", due: day(10)))
let assert Ok(#(s, runtime.Refused("already lent"))) =
  runtime.submit(s, "second", app.loan, Lend("emma", "ana", due: day(10)))
// The same ID and command returns the recorded outcome.
let assert Ok(#(s, runtime.Accepted(Nil))) =
  runtime.submit(s, "first", app.loan, Lend("emma", "ana", due: day(10)))
// A memory store's clock starts with 1970 and only moves forward.
let assert Ok(s) = runtime.at(s, day(9))
let assert Ok([]) = runtime.ready(s, 10)
let assert Ok(s) = runtime.at(s, day(10))
let assert Ok([due]) = runtime.ready(s, 10)
// A delivery returns what its turn recorded, as encoded text.
let assert Ok(#(s, runtime.Recorded("loan", runtime.Accepted(_)))) =
  runtime.deliver(s, due)
let assert Ok(Loan(late: True, ..)) = dict.get(runtime.data(s).loans, "emma")
let assert Ok(#(s, runtime.Accepted(Nil))) =
  runtime.submit(s, "back", app.loan, Return("emma"))
let assert True = dict.is_empty(runtime.data(s).loans)
```

### On PostgreSQL

The application starts a `pog` pool and passes its name.
[OPERATIONS.md](OPERATIONS.md#starting-the-application) shows how to configure
one. The database stamps
each turn with its own clock, in whole milliseconds. `start` runs a delivery
worker, which here marks the loan late:

```gleam
pub fn postgres(pool: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = loans.new(loans.postgres())
  // Checks Shire's tables and the revision, and runs no DDL.
  let assert Ok(store) = runtime.open(app.definition, pool)
  let db = pog.named_connection(pool)
  let assert Ok(_) = sql.add_member(db, "ana")
  let assert Ok(started) = runtime.start(store, duration.milliseconds(50))
  // The database stamps each turn with its own clock.
  let assert Ok(now) = runtime.now(store)
  let due = timestamp.add(now, duration.seconds(1))
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(store, "first", app.loan, Lend("emma", "ana", due:))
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

The `let assert` lines keep the example short. A service handles each outcome
and fault:
[what a caller does with each result](DESIGN.md#what-a-caller-does-with-each-result).

A call answers within 10 seconds: until then the store waits for other turns and
tries again after a conflict by itself. `runtime.within(store, limit)` gives a
call another limit. `runtime.observed(store, by: name)` tells a process of yours how
each call ended and where its time went
([OPERATIONS.md](OPERATIONS.md#monitoring)).

### To another context

What others may want to know, a context announces as an **event**. Each listener
subscribes where the contexts are connected, and gets a copy of its own, with its
own queue, retries and receipt. The sender changes nothing for a new one. From
[`announced`](examples/src/announced.gleam):

```gleam
react: fn(step, _) { [event.announce(placed, step.change)] },
```

```gleam
event.subscribe(placed, "billing", to: billing.take, command: fn(placed) {
  #(placed.order, placed.total)
}),
```

What one other context shall do goes through an **outlet**. A link joins the two:
pure functions between their types. In
[`handoff`](examples/src/handoff.gleam) an award in one context is a credit at
the bank:

```gleam
/// What an award pays is a credit at the bank.
fn pays(awards: Awards(m), bank: Bank(n)) -> Link {
  link.forward(from: awards.pay, to: bank.credit, command: fn(credit) { credit })
}
```

`link.request` also brings the answer or the refusal back, as a command of the
context that asked, also when the other one owes it and settles later. The same link runs on PostgreSQL:

```gleam
let assert Ok(next) = runtime.link(reopened, pays(awards, bank), to: books)
```

and in memory, where `shire/simulation` runs many orders of the deliveries,
repeats them, and stops them after each commit. Each side commits by itself, so
[read which of the two to use, and what they do not promise](STORAGE.md#sending-to-another-context).

## The first service in production

The steps in order, each with the part of the guides that it needs. Leave the
rest for when you meet it.

1. **Write the context**: [rules](#the-rules), [tables](#the-tables) and
   [ports](#the-port). Read [what to load and what to
   save](STORAGE.md#what-to-load-and-what-to-save).
2. **Wrap the codec of every command, answer and refusal in `codec.initial`.**
   That fixes how each is written, so that a later release can [change
   it](STORAGE.md#when-a-message-format-changes).
3. **Test it**: [the same commands on both
   stores](STORAGE.md#one-list-of-commands-both-stores), under
   [`runtime.checked`](STORAGE.md#runtimechecked), and a [race
   test](STORAGE.md#a-race-test) for each rule over shared rows.
4. **Connect it** to [another context](#to-another-context) or to [an outside
   service](STORAGE.md#asking-an-outside-service).
5. **Give each request an ID that its sender keeps for every retry**, and handle
   [each result](DESIGN.md#what-a-caller-does-with-each-result).
6. **Start it** with a [pool and a
   worker](OPERATIONS.md#starting-the-application) under a supervisor, and look at
   the [pool's size](OPERATIONS.md#pool-size-and-busy).
7. **Check in CI**: `gleam run -m shire/migration -- check`
   ([what it reads](STORAGE.md#checking-every-file)) and
   `gleam run -m squirrel check`.
8. **Install it**: [apply the files](OPERATIONS.md#install) as the owner, and
   [grant the application's role](OPERATIONS.md#database-roles) its rights.
9. **Watch it**: [what to alert on](OPERATIONS.md#monitoring), and [what to do
   with a paused item](OPERATIONS.md#quarantine-and-repair).
10. **Back it up**, and [restore it
    once](OPERATIONS.md#backup-and-restore) before you need to.
11. **Release the next version**: [does it raise the
    revision](STORAGE.md#when-to-raise-the-revision), and [the
    steps](OPERATIONS.md#releases).

## Where to go next

| Read | To |
| --- | --- |
| [STORAGE.md](STORAGE.md) | write a context: what to load, rules over many rows, releases, tests |
| [OPERATIONS.md](OPERATIONS.md) | run one: install, release, roles, supervision, monitoring, repair, backup |
| [DESIGN.md](DESIGN.md) | know exactly what Shire guarantees, how, and where it stops |
| [FAILURES.md](FAILURES.md) | see what was tested to go wrong |
| [RESULTS.md](RESULTS.md) | see what the gate checks, and measurements |
| [RELEASE.md](RELEASE.md), [PROPOSALS.md](PROPOSALS.md) | see what 1.0 needs, and which changes are open |

The modules, each with its own documentation:

| Module | Holds |
| --- | --- |
| [`shire/context`](src/shire/context.gleam) | A named scope with its workflows: one schema on PostgreSQL. |
| [`shire/workflow`](src/shire/workflow.gleam) | A workflow's address and rules, and the effects `react` returns. |
| [`shire/port`](src/shire/port.gleam) | `load` and `save`, for PostgreSQL or memory. |
| [`shire/runtime`](src/shire/runtime.gleam) | Stores, `submit` and `deliver`, audit and replay, the worker, operations. |
| [`shire/codec`](src/shire/codec.gleam) | How commands, answers and keys are written as text. |
| [`shire/error`](src/shire/error.gleam) | The faults. |
| [`shire/telemetry`](src/shire/telemetry.gleam) | The events of an observed store, and the process that handles them. |
| [`shire/migration`](src/shire/migration.gleam) | The command that writes migration files and checks them. |
| [`shire/event`](src/shire/event.gleam) | What a context announces, who subscribes to it, and the past for a new listener. |
| [`shire/link`](src/shire/link.gleam) | How an outlet of one context reaches an address of another. |
| [`shire/simulation`](src/shire/simulation.gleam) | Many schedules of one or several contexts in memory, each repeatable. |
| [`shire/schedule`](src/shire/schedule.gleam) | A schedule, its trace and its failure, as plain values. |
| [`shire/conformance`](src/shire/conformance.gleam) | The same commands on a memory store and a PostgreSQL store, and the first difference. |

Examples to read, in [`examples/src/`](examples/src/):

| Module | Shows |
| --- | --- |
| `quickstart` | The smallest context, in memory |
| `ids` | A type for each kind of ID |
| `reminders` | The smallest use of a deadline |
| `bank`, `booking`, `roster`, `billing` | Two rows changed together, a pinned fact, a rule over many rows, a total kept in one row |
| `announced` | An event with two listeners, in memory |
| `handoff`, `payout` | A link to another context, in memory and on PostgreSQL; a receiver written by hand. In both an acknowledgement is lost |
| `asking` | An outside service that is asked, and its answer from the receiver or by a webhook |
| `automatic` | The worker, quarantine, repair and resume |
| `new_case` | A command that gets another case, twice, and a client that retries across the release |
| `formats`, `replies`, `upgrade_safety` | Changed message formats; a release beside open nodes |

Three complete applications use only the public API:
[the pilot](pilot/README.md), a case desk packaged for deployment;
[a ledger](consumers/ledger/FRICTION.md); and
[reservations](consumers/reservations/FRICTION.md) across two contexts.

## Work on Shire

`gleam test` runs the unit tests. The scripts create and delete PostgreSQL
clusters of their own and touch no existing database. They run from any folder
and need Git, Bash, Gleam, Erlang/OTP, rebar3, the PostgreSQL server tools and a
user that is not root.

| Script | Does |
| --- | --- |
| `scripts/check` | The whole gate, several parts at a time. `scripts/check <part>` runs one alone. Without the tools it runs itself again in a pinned Nix shell. |
| `scripts/qualify` | The gate, with what an event, an order and owed replies cost, and 100,000 simulated schedules |
| `scripts/bench <module>` | One example module on its own cluster, for measurements |
| `scripts/hosts` | Nodes that are killed, cut off or replaced, wrong clocks, and a failover, in containers of one machine. It needs Docker, and names an image that is missing. `--processes` needs no Docker. The gate only compiles it |
| `scripts/generate <project>` | Writes the Gleam code of a project's SQL files |
| `scripts/excerpts` | Compares the code in these documents with its sources |
| `scripts/templates` | Compares the migration files Shire writes with those of the last release |
| `scripts/packaged <archive>` | Uses a source archive from an application outside the repository |
