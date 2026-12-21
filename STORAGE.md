# Storage through load and save

Folio stops modelling application data. Each workflow gets a port: `load` reads
its state inside the turn, `save` writes the state that was decided. The owner's
decision (2026-12-21):

> The point of having a relational database is to properly have tables that are
> meaningful. Otherwise, we could go to a key value store. So I think the
> library should be agnostic to it, and then it's a responsibility to the
> developer if he wants to represent its data as tables and relational database
> that it do so and then manages this. … just have a basic interface where we
> provide way how we load data structures, and we load the state data structure
> and save the updated state data structure, and maybe that's it. Maybe with
> some diff information, and then it's up to whoever is implementing that to
> depend on the backend to provide better use. So let's keep it simple and
> flexible.

This replaces `STORAGE-SQL.md`. It is a design; no code has changed. "Today"
means production `820ce02`. *Tested* marks what ran on a throwaway copy of that
engine, against PostgreSQL 17.11 with pog 4.1.0, Squirrel 4.7.0 and Cigogne
5.0.6. Sections 1 to 6 are for an application developer. Sections 7 to 12 hold
the mechanism, the measurements and the plan.

## 1 · The idea

- `decide`, `evolve` and `react` stay pure and never see a database.
- `load` returns two values. The **state** is what this workflow changes. The
  **facts** are what it only reads; `evolve` never touches them.
- On PostgreSQL the port gets the turn's own connection. Load, decide, save,
  receipt and queued work commit together, serializable.
- In memory the port gets the application's own value and returns the next one.
- A definition is built for one backend, with its ports inside. A missing port,
  or one with another backend or other types, does not compile.
- Folio owns four tables in each context's schema. The developer owns every
  other table there, its migrations and its queries. A port writes only tables
  of its own context.

## 2 · One complete context

A library lends books. A member must exist, and a loan becomes late at its due
time. The code below is the module without its imports and its command
codec. It compiled and ran on both stores (*tested*).

### 2.1 Rules

```gleam
pub type Command {
  Lend(book: String, member: String, days: Int)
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
  Loans(definition: context.Definition(mode), loan: Address(Command, Nil, String))
}

const day = 86_400_000

pub fn new(port: LoanPort(mode)) -> Result(Loans(mode), context.Problem) {
  let ctx = context.rooted("loans", codec.text) |> context.revision(1)
  let #(ctx, loan) =
    workflow.at(ctx, "loan", key: fn(c: Command) { c.book },
      command: codec.initial("loan", command()),
      answer: codec.initial("loan answer", codec.unit),
      refusal: codec.initial("loan refusal", codec.text))
  let lending =
    workflow.define(loan, port,
      decide: fn(loan, member, command, now) {
        case command, loan, member {
          Lend(days:, ..), None, Known if days < 1 || days > 60 -> Refuse("days")
          Lend(book, member, days), None, Known ->
            Accept(Nil, Change(book, Some(Loan(member, now + days * day, False))))
          Lend(..), None, _ -> Refuse("unknown member")
          Lend(..), Some(_), _ -> Refuse("already lent")
          Return(book), Some(_), _ -> Accept(Nil, Change(book, None))
          Overdue(book), Some(loan), _ ->
            Accept(Nil, Change(book, Some(Loan(..loan, late: True))))
          Return(_), None, _ | Overdue(_), None, _ -> Refuse("not lent")
        }
      },
      evolve: fn(_, change: Change) { change.loan },
      react: fn(after, change: Change, _) {
        case after {
          Some(Loan(late: True, ..)) -> []
          Some(Loan(due:, ..)) ->
            [workflow.arm(loan, Overdue(change.book), slot: "due", due:)]
          None -> [workflow.disarm("due")]
        }
      })
  use definition <- result.map(ctx |> context.workflow(lending) |> context.build)
  Loans(definition, loan)
}
```

- `mode` says which backend a value is for. `new` is written once.
- `Member` is the fact. `Unread` says in the type that returning a book does not
  look at the member. A workflow without facts returns `#(state, Nil)`.
- The context's name is fixed in `new`, because it is the name of its schema.
- `context.revision(1)` names the release of the tables this code is written for.
  Left out, it is 0: Folio's tables, and none of your own.
- **`codec.initial` belongs in the first release** of every command, answer and
  refusal codec that may ever change. Section 5.3 shows what it saves.

`command()` is the command's codec, written with `codec.variants` as today.

### 2.2 The PostgreSQL port

Each query is a file in `src/loans/sql/`; Squirrel generates its function and
row type. `member_exists.sql` is `SELECT EXISTS (SELECT 1 FROM loans.members
WHERE id = $1) AS "found!"`.

```gleam
pub fn postgres() -> LoanPort(Postgres) {
  port.postgres(load:, save:)
}

fn load(db, c: Command) -> Result(#(Option(Loan), Member), Failure) {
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

fn save(db, s: Step(Command, Option(Loan), Change)) -> Result(Nil, Failure) {
  case s.after {
    Some(loan) -> {
      use due <- result.try(port.bigint(loan.due))
      port.wrote(sql.put_loan(db, s.command.book, loan.member, due, loan.late), rows: 1)
    }
    None -> port.wrote(sql.remove_loan(db, s.command.book), rows: 1)
  }
}
```

### 2.3 The memory port

Only `runtime.memory` and simulation need it. It is a second port to write and
keep in step; an application that tests on PostgreSQL alone writes one.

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
    })
}
```

### 2.4 The first migration

```sh
gleam run -m folio/migration -- loans      # Folio's tables, revision 0
gleam run -m folio/migration -- loans 1    # a release: revision 0 to 1
```

Each command writes one complete Cigogne file into `priv/migrations` and needs
no database. The first is applied as it is. In the second you add your tables
under the marked lines:

```sql
--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
ALTER VIEW "loans".folio_revision_0 RENAME TO folio_revision_1;
CREATE TABLE loans.members (id text PRIMARY KEY);
CREATE TABLE loans.loans (
  book text PRIMARY KEY, member text NOT NULL REFERENCES loans.members (id),
  due bigint NOT NULL, late boolean NOT NULL);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
ALTER VIEW "loans".folio_revision_1 RENAME TO folio_revision_0;
DROP TABLE loans.loans, loans.members;
--- migration:end
```

Then `gleam run -m cigogne all`, `loans.new(loans.postgres())` and
`runtime.open(app.definition, pool)`.

### 2.5 The second release

Members can now be blocked. An old node must not lend to one, so the revision
moves: `context.revision(2)`, a `Blocked` fact, a query that reads the column,
and a file written by `gleam run -m folio/migration -- loans 2`:

```sql
ALTER VIEW "loans".folio_revision_1 RENAME TO folio_revision_2;
ALTER TABLE loans.members ADD COLUMN blocked boolean NOT NULL DEFAULT false;
```

*Tested*: a node of the first release, still running, got `SchemaChanged` on its
next turn and lent nothing.

## 3 · The port

```gleam
// folio/port exports Memory and Postgres; no other module does
pub type Step(c, s, d) { Step(command: c, before: s, change: d, after: s) }
pub fn memory(load: fn(db, c) -> #(s, f), save: fn(db, Step(c, s, d)) -> db)
  -> Port(Memory(db), c, s, f, d)
pub fn postgres(load: fn(pog.Connection, c) -> Result(#(s, f), Failure),
  save: fn(pog.Connection, Step(c, s, d)) -> Result(Nil, Failure))
  -> Port(Postgres, c, s, f, d)
pub fn recorded(port, state: Codec(s), facts: Codec(f)) -> Port(m, c, s, f, d)

// each takes a Squirrel result: Result(pog.Returned(a), pog.QueryError)
pub fn rows(result) -> Result(List(a), Failure)
pub fn optional(result) -> Result(Option(a), Failure)     // more than one row fails
pub fn one(result) -> Result(a, Failure)
pub fn wrote(result, rows: Int) -> Result(Nil, Failure)   // exactly that many

pub fn bigint(n: Int) -> Result(Int, Failure)             // fits 64 bits
pub fn integer(n: Int) -> Result(Int, Failure)            // fits 32 bits
pub fn unexpected(reason: String) -> Failure              // an unreadable row
```

**Use `port.bigint`.** The driver silently wraps an integer that does not fit its
column. *Tested*: a balance of 18,446,744,073,709,551,621 was answered to the
caller and stored as 5. With `port.bigint` the turn faults and nothing commits.

Rules for port authors:

1. `load` and `save` may run several times for one turn. Do nothing in them that
   a rollback cannot undo.
2. `load` never writes.
3. Never open a transaction or savepoint, `SET` a session setting, `LISTEN`, or
   take a session lock. Use only the connection you were given.
4. Send every query result through `rows`, `optional`, `one` or `wrote`, and
   every integer parameter through `bigint` or `integer`. Never `let assert`.
5. Every query returns a type the driver can read. `void` cannot be read: write
   `SELECT f()::text`.
6. Name the schema in the SQL. An unqualified name resolves to the context's own
   schema and nothing else, not even `public`.
7. Any other program that writes a table a decision reads must write it in a
   serializable transaction, or through a workflow.
8. The state holds no value the database generates, such as a default timestamp.
9. A duplicate-key fault means some writer did not read that key first. If both
   turns read the missing row, the loser is retried instead (*tested*).
10. A column type change needs a new revision.
11. A command may name one row twice, such as a transfer to the same account.
    Two writes then leave the last one. `decide` must refuse such a command;
    the old engine did it with `DuplicateWrite`.
12. A list in the state needs one order on both sides: `COLLATE "C"` with `ORDER
    BY` in SQL, and a sort in `evolve`.

`save` cannot refuse; `decide` refuses, from what `load` returned. A constraint
in the schema is a backstop: breaking one, even a deferred one at `COMMIT`,
answers `Constraint(name)`, and the message ID works once the cause is repaired.
A worker pauses an item at its third fault; `runtime.resume` releases it.

## 4 · A rule over many rows

Reservations hold stock, and "held + confirmed ≤ stock" spans many holds. The
SKU's row carries the total, so a placement reads one row:

```sql
CREATE TABLE inventory.skus (
  sku text PRIMARY KEY, stock bigint NOT NULL, taken bigint NOT NULL DEFAULT 0,
  CHECK (taken >= 0 AND taken <= stock));
```

```gleam
// decide, for a placement. The state is the hold, the shelf is a fact.
Place(_, _, reference, quantity, expires_at), None, Shelf(stock, taken) ->
  case stock - taken {
    free if quantity <= free ->
      Accept(Placed(free - quantity),
        change(Hold(reference, quantity, expires_at, Held)))
    free -> Refuse(Oversubscribed(quantity, free))
  }

// save, for a hold. `takes` is its quantity while held or confirmed, otherwise 0.
use moved <- result.try(port.bigint(takes(s.after) - takes(s.before)))
// if moved is not 0: UPDATE inventory.skus SET taken = taken + $2 WHERE sku = $1
// then insert the hold, or update its status
```

Summing the holds needs no counter, but PostgreSQL scans a small table whole, and
then turns on different SKUs conflict. *Tested* with 8 workers on their own SKUs:
the counter placed 3,530 holds a second with 0.5% retried, the sum 1,245 with 5%.
Sum when the path is quiet. A counter needs an audit query that compares it with
the sum.

Against `context.invariant` an operator loses the check on a writer that forgot
the rule. Use one shared function for the read, a `CHECK` where SQL can state
the rule, and a scheduled audit query. Concrete loss: the ledger's `reopen` reads
only its own invoice; it must now load the open total, or it breaks
`credit_limit`.

## 5 · Releases

### 5.1 When to change the revision

**When the old code must not write beside the new**: a new column that old code
would leave at its default, a changed column type, a changed message format. For
another change of a rule it is your choice; without a new revision, old nodes
decide by the old rule until they stop. A new workflow, an index, or a table
nobody reads yet needs none.

Never reuse a number for other tables. Forgetting one half, the number in the
code or the line in the migration, makes `open` refuse. **Forgetting both is not
protected**: old and new code run side by side, and review is the only guard.

### 5.2 Making a release

1. Write the file with `folio/migration`, add the DDL, change the number.
2. If a message codec changed, ask the new code what it cannot read (5.3).
3. Apply it with `cigogne up`, one release at a time.
4. Start the new nodes, stop the old ones. From step 3 on, old nodes answer
   `SchemaChanged` and their workers halt. Service pauses until the new nodes are
   up; IDs stay unused and tickets stay pending.

**Keep it short, and keep the rename first.** Turns wait while the file runs.
*Tested*: with the rename last, a slow old turn committed a row that a copied
table missed. If the DDL cannot get a lock in 2 seconds, or a statement takes 4,
the file fails whole and frees the name; apply it again (*tested*, behind a long
reader). Do not remove the two limits. A longer backfill runs before this
release or after it, never while the name is held.

**Restamp a file when you rebase.** Cigogne applies a file whose stamp is older
than the last applied one, but a down undoes the newest stamp, not the last
applied (*tested*).

### 5.3 When a message format changes

Commands, answers and refusals are stored as text, and a new codec meets the old
text. *Tested*, for each codec changed on its own:

| Changed | An old ID sent again | Pending work |
| --- | --- | --- |
| command, wrapped with `codec.initial`, now `codec.upgrade` | the old answer | delivered |
| command, never wrapped | `ReusedId` | `Corrupt`, counted, paused at the third |
| answer or refusal, old text no longer reads | `Corrupt` | not affected |
| answer or refusal, **old text reads as something else** | **a wrong answer**: 700 came back as 7 | not affected |
| key | `ReusedId` | delivered, but the instance has a new name: its old timer is neither replaced nor disarmed |

- `audit` still returns every old receipt.
- **A codec that was never wrapped** can still be changed. Write a `codec.custom`
  whose type remembers which form it read and writes that form back, as
  `codec.Revision` does. Both columns then behave as in the first row (*tested*).
  A codec that turns the old form into the new one does not work: the text must
  come back byte for byte.
- **A key format is permanent.** Changing it has no remedy except draining the
  timers first.
- `open` refuses other formats at the same revision with `SchemaChanged`: the
  new number was forgotten. `codec.upgrade` keeps the format's name, so `open`
  cannot see it; it needs a new revision all the same, because old code cannot
  read the new commands.

```gleam
runtime.unreadable(definition, pool)   // Result(List(#(String, String)), Fault)
```

It pages through the pending work and returns the ID and workflow of each item
that this definition's codecs cannot read back exactly. It works at any
revision and needs no open store: run it from the new code before the release,
and from the old code before a down, when that code cannot `open` yet
(*tested*). Run it again once the other nodes have stopped, for work they queued
meanwhile. An item missed here pauses, and `runtime.resume` releases it after a
repair.

### 5.4 Going back

`cigogne down` renames the view back, and old code opens again. You write the
rest of the down: undo the DDL, and copy back what only the new tables hold.
Folio's first file refuses its own down while receipts or pending work exist.

### 5.5 Backup and restore

Cigogne keeps its history in `public._migrations`, outside the context's schema
and shared by all contexts of the database. A dump of the whole database holds
both; prefer it. For one context take two dumps, `-n loans` and
`-t public._migrations`: in one command `-t` switches `-n` off. *Tested*:

- **Restored without the history:** `cigogne all` starts from the first file, fails
  because the tables exist, and changes nothing. Restore the history. The view's
  name says which release the schema is at.
- **Restored with the rows of absent contexts:** Cigogne believes they are
  installed. Delete their rows by name, and `cigogne all` creates them.

## 6 · Testing

A scenario is one function over any store. Run it on both:

```gleam
fn scenario(s: Store(m), app: Loans(m), pass: fn(Store(m), Int) -> Store(m)) -> Store(m)
```

It takes the built record, because an address belongs to the definition it was
built with. `pass` moves the clock: `runtime.at` in memory, a sleep on
PostgreSQL, so shared deadlines are short.

**`runtime.checked(store)`** loads again after each `save`, in the same turn, and
faults unless the state equals `after`. Wrap the store in every test that runs a
port; not in production, where it doubles the reads. **Without it a wrong `save`
is silent.** It does not see a fact that `load` missed, a mistake that `load` and
`save` share, a write to a table `load` does not read, or a race.

A race needs one concurrent test per shared rule: two turns that each fit but
together break it. Hold one after its `load`, commit the other, then release the
first. `race` in `examples/src/adversity_capacity.gleam` is the model.

**On a small database such a test can pass although `load` reads a fact outside
the turn.** PostgreSQL tracks a lookup in an index by page. Every turn looks its
message ID up in the journal and adds its receipt there, and a small journal is
one page, so any two concurrent turns conflict. One runs again, and its second
load sees the other's commit. In a large journal they seldom conflict, and the
rule breaks. Your own tables do the same where both turns look a row up and add
one. So a race test needs:

- a control: the same schedule over a `load` that reads the fact on another
  connection. It must break the rule; until it does, the test proves nothing;
- if the control holds the rule, a few thousand rows between the two turns' keys:
  in the journal between their message IDs, and in your table between their rows;
- the real port on the same data, which must run again and keep the rule.

A crowd of concurrent turns does not replace the control. A pool of one
connection turns a port that uses another connection into a fault.

## 7 · The turn

One PostgreSQL attempt. Admission stays as it is: one turn per key, and a
bounded number of attempts per context. There is no context-wide lock:

1. `BEGIN`, serializable. The prelude sets the timeouts (750 ms for a lock, 5 s
   for a statement), `search_path` and `folio.turn`. It names no table.
2. One statement holds the fence (section 8), reads the clock and looks up the
   receipt by ID. If there is one, answer from it: a duplicate never loads.
3. Claim the instance row; for a delivery, take the pending row.
4. `load`, then `decide`, `evolve`, `react`. If accepted or owed, `save`.
5. Insert the receipt, but only if the turn's transaction is still the one from
   step 1. Then arm, disarm and queue. `COMMIT`.

Memory runs the same steps on a value and keeps the old value on any fault.

### 7.1 Errors

| What happened in a port | Result |
| --- | --- |
| 40001, 40P01, 55P03 | retried; then `Busy` |
| the same behind a `let assert` | the same: Folio recognises the error in the raise |
| socket closed, 57P0, 08 | connection lost: retried; after `COMMIT` was sent, `Uncertain` |
| the turn passed 5 s, when the driver closes the connection | `Storage("57014")`, counted, not retried |
| a constraint | `Constraint(name)` |
| other SQLSTATE | `Storage(sqlstate)` |
| wrong number of rows, integer out of range, a value the driver cannot read | `Port(reason)` |
| a row that does not decode | `Corrupt("sql row")` |
| any other raise | rolls back; a worker counts `CallbackFailed`, a direct `submit` raises, as today |
| a helper's failure that the port drops | Folio remembers it and the turn faults |
| a raw query error that the port drops | `Storage("25P02")`; nothing commits |

The port-specific rows are *tested*; the connection rows are today's
classification, unchanged. The driver reports a closed socket and the 5 s limit with
the same value, so Folio tells them apart by the time since checkout. Without
that, a turn of 5.5 s was retried for 27 s, then `Busy`.

### 7.2 What a serializable transaction does not protect

| Mistake in a port | Outcome |
| --- | --- |
| commits early with a nested `pog.transaction` | that commit fails, because the claim points at a receipt that does not exist yet (a deferred foreign key). The turn faults |
| rolls back early in a nested transaction | the receipt is not inserted. The turn faults |
| uses another connection | not prevented. In tests, a pool of one connection makes it a fault |
| decides on a fact `load` did not read | not detected by a serial test; needs a concurrent test (section 6) |
| `save` writes something other than `after` | **silent in production**; found by `checked` |

**In both nested cases the port's own later writes escape.** The transaction is
over, so each later statement commits by itself (*tested*). Folio's part is safe:
no receipt, claim or pending row was left, and a taken ticket was still pending.
The receipt is the first thing Folio writes after the port, and the deferred key
holds the claim.

`SET CONSTRAINTS ALL IMMEDIATE` also trips Folio's own deferred key: name yours.

## 8 · The fence

The receipt statement selects `FROM "loans".folio_engine_4,
"loans".folio_revision_2` and joins the receipt. Three properties of PostgreSQL
do the work, with no extra round trip:

- Names are looked up in the current catalog. A missing one is `SchemaChanged`
  before anything is loaded or taken.
- Reading a view locks its name until commit, so a rename waits for turns in
  flight, and turns wait for a rename that is not committed.
- `pg_class` read as data follows the transaction's snapshot. The statement also
  checks that its snapshot holds the name. If not, the snapshot is older than
  the release, and the turn is retried.

| Schedule (*tested*) | Result |
| --- | --- |
| an old turn is running when the release starts | the rename waits; the turn commits at the old revision |
| a turn starts while the release is uncommitted | waits, then `SchemaChanged`; served if the release rolls back |
| the name is held for 40 s, two nodes with 16 connections and 32 callers each | the only failure is `Busy`; 32 backends before, 32 during |
| a worker with a due item behind a name held 26 s | the item had no failure counted and was delivered afterwards |
| the name flips every few ms for 40 s, 12 callers on two revisions | no turn decided on the other revision's data |
| two releases to the same number | the second fails: the old name does not exist |

Two controls show what each part does. With the names in the prelude, before the
lock timeout applied, backends in the 40 s case waited behind closed connections:
32 grew to 47, and callers got `Storage("57014")`, which a worker counts. Without the snapshot check, the flipping case decided
9,139 times on the other revision's data.

**A caller can wait long for `Busy`.** One attempt gives up after 750 ms, but
admission may queue each of the 5 attempts for up to 5 s, as today. The longest
call in the 40 s case took 25 s.

**Cost.** Moving the fence was within noise (0.98 of the turns, median of 12 paired
runs of the smallest turn on a local connection). The snapshot check costs about
5% there (0.95) and no round trip. A lock taken in its own statement costs one:
at 1 ms per round trip, `LOCK TABLE` gave 395 turns a second, `FOR SHARE` 407, and
the name 480.

**`folio_formats`** holds one row per workflow: its formats and the revision they
belong to. At `open`, under the application role, a row of the same revision
must match, or the answer is `SchemaChanged`. A missing row, or one of another
revision, is written anew. *Tested*: the same formats at a new revision, then
other formats without a new number, was refused.

## 9 · Folio's own tables

One schema per context, as today, so dumps, roles and upgrades stay per context.
A new installation has `folio_journal`, `folio_instances`, `folio_pending` and
`folio_formats`, and the views `folio_engine_4` and `folio_revision_0`.
`open` keeps today's catalog check of these tables, and drops the check of the
application's.

### 9.1 The files

| Command | Writes |
| --- | --- |
| `folio/migration -- loans` | the four tables and two views, for a new installation |
| `folio/migration -- loans adopt` | the same result over an older Folio, in place |
| `folio/migration -- loans 7` | the release from 6 to 7 |

- Every file starts both directions with its isolation level and the two
  timeouts. The schema's name is quoted. A step is written once: a second call
  refuses.
- **Read committed**, so that each statement sees what the turns it waited for
  have committed. *Tested* in a database that defaults to `repeatable read`:
  without the line, the first file's down dropped the tables with a receipt
  committed while it waited, and a release that copies rows missed one. Behind a
  migration of yours in the same batch, such a database refuses the line and
  nothing is applied; apply yours first, alone.
- The template of an engine version is never edited after release. The next
  engine version adds one, which renames `folio_engine_4` to `folio_engine_5`.
- New in `folio_instances` is `turn text`, with a deferred foreign key to
  `folio_journal`, for the guard in 7.2.
- The first file's down drops the two views **before** it looks for rows, so
  turns in flight finish first. *Tested*: looking first, it missed a turn that
  was still running and dropped the tables with its receipt.

*Tested* with the real Cigogne: a new installation up, down and up; a release as
written, and with DDL, up and down; adoption from 0.1 (`5e8e15a`) and `125af44`,
ending with the columns, indexes and constraints of a new installation. The
first file applied over an old installation fails and changes nothing.

**Cigogne gives 5 seconds to a whole batch.** `cigogne all` runs consecutive
migrations in one transaction, and the driver closes the connection after 5 s.
Nothing commits, but PostgreSQL finishes the statement it is in and holds the
locks until then: *tested*, a release without the two timeouts kept the name
locked after Cigogne had given up.

### 9.2 Adopting an older installation

Stop the fleet once, because older binaries read their fence from a row. Apply
the `adopt` file, then a release that copies the old text tables into your own.
Typed `records` and `children` tables need no copy.

- *Tested* from `125af44`: an old handle got `SchemaChanged`, and old IDs answered
  with their old outcome.
- `folio_versions` stays, only here, to refuse older binaries. Nothing in a new
  installation reads it.
- The down of the `adopt` file loses no receipt, and the binary of `125af44`
  opened and served again (*tested*). Over 0.1 the down leaves the layout of
  `125af44`, with every row, so 0.1 itself answers `SchemaChanged`: to go back to
  it, restore a backup.
- An old receipt of a broken reference or invariant has no outcome any more.
  Its ID answers `Corrupt("reference aliases")` (*not yet tested*).
- `folio_formats` starts from the old formats, marked as revision 0.

### 9.3 Queries and grants

Folio's queries become `.sql` files with unqualified names in
`src/folio/internal/store/sql/`, generated by Squirrel; the prelude's
`search_path` finds the schema. To generate them, apply the first file for a
schema `template` and run `ALTER DATABASE … SET search_path = template`
(*tested*).

The application role (*tested*) needs `USAGE` on the schema; `SELECT` on the two
views; `SELECT, INSERT` on `folio_journal`; `SELECT, INSERT, UPDATE` on
`folio_instances` and `folio_formats`; all four on `folio_pending`. Pruning also
needs `UPDATE` on `folio_journal`. Grants survive the renaming of a view.

## 10 · Replay, and what else changes

A receipt always stores the command, the time and the outcome. Audit and
deduplication need nothing more. Evidence for replay is a choice per workflow:
`port.postgres(load:, save:) |> port.recorded(state:, facts:)`. The receipt then
also stores the state and facts as loaded, a digest of the state after, and the
effects. The choice sits on the port because a finished workflow no longer shows
those two types. For an order view that took
133 bytes with 1 line and 12,073 with 200.

`replay` answers `Reproduced` or `Diverged` only for a recorded receipt at the
same revision and formats. Otherwise it answers `InsufficientEvidence`, or
`TraceExpired` if pruned.

- An address from another build of the definition answers `Mismatch`, as today.
  `simulation` gains a `db` type parameter.
- **Gone:** `storage`, `columns`, `data`; `context.invariant` and its problems;
  `runtime.migrate`; `runtime.inspect`, since the application queries its own
  tables; `ReadLimit`, `MissingRow`, `StaleWrite`, `DuplicateWrite`;
  `ReferenceViolation` and `InvariantViolation`, from `Outcome` and from `Replay`.
- **New:** `folio/port`, `folio/migration`, `context.revision`, `runtime.data`,
  `runtime.checked`, `runtime.unreadable`, the fault `Port(reason)`.

## 11 · Plan for this repository

No release between phases. Each ends with a green gate. 72 Gleam files use a
removed module or call `inspect` or `migrate`: 37 examples, 21 in `test`, 6 in
the reservations consumer, 5 in the ledger, 2 in the pilot, 1 script.

| Phase | Work |
| --- | --- |
| **A · Port inside** | `define` takes a `Port`, and today's `storage.*` mappings return one, so both forms build side by side. `port.postgres`, `port.memory`, the receipt guard, the errors of 7.1, `checked`, `recorded`, trace version 2 |
| **B · Fence and files** | `folio/migration` with its three files; the two views, read with the receipt; `folio_formats`; `unreadable`; adoption from 0.1 and `125af44`, and the way back; `upgrade_safety`, rewritten for this fence from branch `task/review-contract`. Tooling for C: Squirrel and Cigogne in each `gleam.toml`, loopback TCP in the clusters of `scripts/check`, `scripts/bench` and both `run.sh`, and one generation database with every schema |
| **C · Conversion** | examples, tests, pilot and consumers move to written ports, each with its own migrations and queries. Parallel, by file ownership. The packaged pilot has no Gleam project around it, so it runs its migrations through Cigogne's library API and gets its own query behind `inspect` |
| **D · Removal** | `storage`, `columns`, `data`, invariants, references, `internal/records`, `rows`, `fields`, the catalog check of application tables, `migrate`, `inspect`. README, DESIGN, OPERATIONS, FAILURES, SURFACE, RELEASE, PROPOSALS, the pilot's README and both FRICTION files updated; MAPPINGS deleted. README changes with `doc_readme` in C |
| **E · Folio's queries** | Squirrel for the internals, release packaging with the templates, a fresh `scripts/bench overhead` |

B comes before C because the converted examples contain migrations that rename
the revision view; written earlier, they would all be written twice. E depends
on nothing in C or D.

`test/previous.gleam` declares the old contract with this release's API and
converts in C. `scripts/previous.gleam` runs only against the old engine and
stays as it is. The reservations consumer keeps its `HoldChange` type.

**Retired guarantees**, and the form in which each test keeps its subject:

| Retired | Tests | They become |
| --- | --- | --- |
| declared references and their durable refusal | `links`, `order_lines`, parts of `replay_test` | a refusal from a loaded fact, and a foreign key as `Constraint`; an old receipt that answers `Corrupt` |
| declared invariants | `invariant_test`, `invariant_check`, `capped`, `crew` | load and decide, under concurrency |
| table kinds and slices checked by the compiler | table cases in `scripts/rejections` | a missing port, a foreign port and a wrong backend are rejected |
| read limits, write authority from a read | `cells_test`, `cells_check`, parts of `folio_test` | `wrote` and `checked` |
| catalog drift check, automatic tables | `catalog_checks`, `mapping_test` | the migration file and its shape |
| rollback without a schema step | `deployment`, `migrations` | the down of a release, and the additive case |

New library tests: every *tested* row in this document. **The gate** adds
`cigogne all`, all the way down, and all again; `squirrel check`; and a comparison
of released templates with their tag.

## 12 · Risks, and what would bring each thing back

| Risk or loss | Signal to act on | Then |
| --- | --- | --- |
| a wrong `save` is silent in production without `checked` | one mismatch found outside a test | check a sample of turns in production |
| a writer forgets a shared rule | the audit query finds a breach | a check hook on the context, after `save` |
| a write escapes after a nested transaction | one occurrence outside a test | give ports a wrapped connection that cannot open one |
| an integer reaches a query without `port.bigint` | one wrapped value | generate the check with the queries |
| both halves of a release are forgotten | a stale writer in production | compare the last applied migration with the code |
| service pauses at each new revision | a consumer cannot accept it | let a definition serve two revisions |
| callers wait 25 s for `Busy` | a caller's own deadline passes first | a total time limit for admission |
| Cigogne's 5 s limit | a migration that cannot be split | ask upstream for a timeout setting |
