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
5.0.6. The code in section 1 is taken from it.

## 1 · Overview and three worked cases

- `decide`, `evolve` and `react` stay pure and never see a database.
- `load` returns two values. The **state** is what this workflow changes. The
  **facts** are what it only reads. `evolve` never touches facts.
- On PostgreSQL the port gets the turn's own connection. Load, decide, save,
  receipt and queued work commit together, serializable.
- In memory the port gets the application's own value and returns the next one.
- A definition is built for one backend, with its ports inside. A missing port,
  or one with another backend or other types, does not compile.
- Folio owns a few tables in each context's schema. The developer owns every
  other table, its migrations and its queries.

### 1.1 The bank (`examples/src/bank.gleam`)

One function builds the context for either backend; `mode` says which.

```gleam
pub type Ports(mode) {
  Ports(credit: Port(mode, Credit, Int, Nil, Int),
    move: Port(mode, Move, #(Int, Int), Nil, Int),
    assign: Port(mode, Assign, Option(String), Bool, String))
}

pub fn new(name: String, ports: Ports(mode)) -> Result(Bank(mode), Problem) {
  let alias =
    workflow.define(assign, ports.assign,
      decide: fn(owner, account_exists, c: Assign, _now) {
        case owner, account_exists {
          Some(_), _ -> Refuse("taken")
          None, False -> Refuse("unknown account")
          None, True -> Accept(Nil, c.1)
        }
      },
      evolve: fn(_, owner) { Some(owner) },
      react: fn(_, _, _) { [] })
  // the addresses, deposit and transfer as today, then context.build
}
```

A port's type reads: backend, command, state, facts, change. `assign` has the
fact "the account exists", which today is a declared reference. `credit` has no
facts, so its `load` returns `#(balance, Nil)` and its `decide` ignores the
argument. There is no second form of `define` for that case.

The memory port. `Books` is the application's type; Folio never looks inside.

```gleam
pub type Books { Books(balances: Dict(String, Int), aliases: Dict(String, String)) }

pub fn memory() -> Ports(Memory(Books)) {
  Ports(
    assign: port.memory(
      load: fn(b: Books, c: Assign) {
        #(dict.get(b.aliases, c.0) |> option.from_result,
          dict.has_key(b.balances, c.1))
      },
      save: fn(b, s) {
        Books(..b, aliases: dict.insert(b.aliases, s.command.0, s.change))
      }),
    // credit and move: a balance is read and put back
  )
}
```

The PostgreSQL port, on the application's own tables:

```sql
CREATE TABLE bank.accounts (id text PRIMARY KEY, balance bigint NOT NULL CHECK (balance >= 0));
CREATE TABLE bank.aliases (alias text PRIMARY KEY, account text NOT NULL REFERENCES bank.accounts (id));
```

Each query is a file in `src/bank/sql/`, and Squirrel generates its function and
row type. `account_exists.sql`, for example, is `SELECT EXISTS (SELECT 1 FROM
bank.accounts WHERE id = $1) AS "found!"` and gives `AccountExistsRow(found: Bool)`.

```gleam
fn write(db, id, n) -> Result(Nil, Failure) {
  use n <- result.try(port.bigint(n))
  port.wrote(sql.put_balance(db, id, n), rows: 1)
}

pub fn postgres() -> Ports(Postgres) {
  Ports(
    assign: port.postgres(
      load: fn(db, c: Assign) {
        use owner <- result.try(port.optional(sql.alias(db, c.0)))
        use account <- result.map(port.one(sql.account_exists(db, c.1)))
        #(option.map(owner, fn(r) { r.account }), account.found)
      },
      save: fn(db, s) {
        port.wrote(sql.put_alias(db, s.command.0, s.change), rows: 1)
      }),
    // credit and move: read a balance, then `write`
  )
}
```

**`port.bigint` is not decoration.** The driver wraps an integer that does not
fit its column, silently. *Tested*: a balance of 18,446,744,073,709,551,621 was
answered to the caller and stored as 5. With `port.bigint` the turn faults and
nothing commits. pog 4.1.0 is the latest release and the driver's main branch
has no fix. Pass every integer parameter through `port.bigint` or
`port.integer`.

### 1.2 A hold against shared stock (`inventory.gleam`)

The rule "held + confirmed ≤ stock" spans many holds. The SKU's row carries the
total, `taken`, so a placement reads one row.

```sql
CREATE TABLE inventory.skus (
  sku text PRIMARY KEY, stock bigint NOT NULL, taken bigint NOT NULL DEFAULT 0,
  CHECK (taken >= 0 AND taken <= stock));
-- inventory.holds: one row per hold, keyed (sku, hold_id), with an enum status
```

The state is the hold; the shelf is a fact. Confirm, cancel and expire do not
need the shelf, so they do not read it, and the type says so.

```gleam
pub type Shelf { Unread NoSku Shelf(stock: Int, taken: Int) }

// decide, for a placement
Place(_, _, reference, quantity, expires_at), None, Shelf(stock, taken) ->
  case stock - taken {
    free if quantity <= free ->
      Accept(Placed(free - quantity),
        change(Hold(reference, quantity, expires_at, Held)))
    free -> Refuse(Oversubscribed(quantity, free))
  }
// evolve
fn(_, change: HoldChange) { Some(change.value) }

fn load_hold(db, c: HoldCommand) -> Result(#(Option(Hold), Shelf), Failure) {
  use row <- result.try(port.optional(sql.hold(db, c.sku, c.hold)))
  let hold = option.map(row, from_row)
  case c {
    Place(..) -> {
      use sku <- result.map(port.optional(sql.sku(db, c.sku)))
      #(hold, shelf(sku))
    }
    Confirm(..) | Cancel(..) | Expire(..) -> Ok(#(hold, Unread))
  }
}

fn save_hold(db, s: Step(HoldCommand, Option(Hold), HoldChange)) -> Result(Nil, Failure) {
  let HoldChange(sku, id, h) = s.change
  use _ <- result.try(case takes(s.after) - takes(s.before) {
    0 -> Ok(Nil)
    n -> port.wrote(sql.take(db, sku, n), rows: 1)
  })
  // then insert the hold, or update its status
}
```

`takes` is the hold's quantity while held or confirmed, and 0 otherwise.
`take.sql` is `UPDATE inventory.skus SET taken = taken + $2 WHERE sku = $1`.

**Counter or sum?** Summing the holds needs no counter, but on a small table
PostgreSQL scans it whole, and then turns on different SKUs conflict. *Tested*,
8 workers placing holds for 5 seconds:

| | Same SKU | Each worker its own SKU |
| --- | --- | --- |
| counter | 1,090 placed/s, 7% more attempts | 3,530 placed/s, 0.5% more |
| sum | 925 placed/s, 7% more | 1,245 placed/s, 5% more |

Use a counter when the total is read on a busy path. Sum when the rows are few,
the path is quiet and a second copy of the truth is not worth keeping. The
counter needs an audit query that compares it with the sum.

### 1.3 An order with lines (`orders.gleam`)

With one workflow the port itself is the argument of `new`. The change already
carries only the lines that changed, so `save` writes only those.

```gleam
  use _ <- result.try(port.wrote(sql.put_order(…), rows: 1))
  use #(sku, line) <- list.try_each(s.change.lines)
  // port.bigint on the quantity, then sql.put_line
```

- A list in the state needs one order on both sides: `sku text COLLATE "C"` with
  `ORDER BY sku` in SQL, and a sort in `evolve`.
- This consumer's `evolve` must change. Today `merge` only updates lines already
  in the view, so a new order evolves to a view with no lines. Nothing reads that
  value today; here it would be saved. `runtime.checked` rejects it (*tested*).

## 2 · Public API after the change

```gleam
// folio/port (new). Memory(db) and Postgres are also exported by folio/runtime.
pub type Port(mode, c, s, f, d)
pub type Step(c, s, d) { Step(command: c, before: s, change: d, after: s) }
pub type Failure
pub fn memory(load: fn(db, c) -> #(s, f), save: fn(db, Step(c, s, d)) -> db)
  -> Port(Memory(db), c, s, f, d)
pub fn postgres(load: fn(pog.Connection, c) -> Result(#(s, f), Failure),
  save: fn(pog.Connection, Step(c, s, d)) -> Result(Nil, Failure))
  -> Port(Postgres, c, s, f, d)
pub fn recorded(port, state: Codec(s), facts: Codec(f)) -> Port(m, c, s, f, d)
// rows, optional, one: read a query's result as List(a), Option(a) or a
pub fn wrote(result, rows: Int) -> Result(Nil, Failure)
pub fn bigint(n: Int) -> Result(Int, Failure)      // 64 bits
pub fn integer(n: Int) -> Result(Int, Failure)     // 32 bits
pub fn unexpected(reason: String) -> Failure       // a row the port cannot read

// folio/workflow
pub fn define(address: Address(c, a, r), port: Port(mode, c, s, f, d),
  decide decide: fn(s, f, c, Int) -> Decision(a, d, r),
  evolve evolve: fn(s, d) -> s,
  react react: fn(s, d, Int) -> List(Effect)) -> Workflow(mode)

// folio/context
pub fn revision(builder: Builder(r, mode), revision: Int) -> Builder(r, mode)

// folio/runtime
pub fn memory(definition: Definition(Memory(db)), db: db) -> Store(Memory(db))
pub fn open(definition: Definition(Postgres), pool) -> Result(Store(Postgres), Fault)
pub fn data(store: Store(Memory(db))) -> db
pub fn checked(store: Store(m)) -> Store(m)
```

- Gone: `storage`, `columns`, `data`; `context.invariant` and its four problems;
  `runtime.migrate`; `runtime.inspect`, since the application queries its own
  tables; the faults `ReadLimit`, `MissingRow`, `StaleWrite`, `DuplicateWrite`.
- New faults: `Port(reason)` and `Undecodable(workflow)`. `simulation` gains a
  `db` type parameter.
- An address belongs to the definition it was built with. A scenario shared by
  two backends therefore takes the built record (`Bank(mode)`) as an argument; an
  address from another build answers `Mismatch`, as today.
- `Outcome` replaces `ReferenceViolation` and `InvariantViolation` with
  `Discarded(rule: String)`. Only old receipts produce it.
- **The memory port is optional.** It is needed only for `runtime.memory` and
  simulation, and it costs a second port to write and keep in step.

### 2.1 Rules for port authors

1. `load` and `save` may run several times for one turn. Do nothing in them that
   a rollback cannot undo.
2. `load` never writes.
3. Never open a transaction or savepoint, `SET` a session setting, `LISTEN`, or
   take a session lock. Use only the connection you were given.
4. Send every query result through `rows`, `optional`, `one` or `wrote`. Do not
   `let assert` on one.
5. Every query returns a type the driver can read. `void` cannot be read: write
   `SELECT f()::text`.
6. Name the schema in the SQL. An unqualified name resolves to the context's own
   schema and nothing else, not even `public`.
7. Any other program that writes a table a decision reads must write it in a
   serializable transaction, or through a workflow.
8. The state holds no value the database generates, such as a default timestamp.
9. A duplicate-key fault means some writer did not read that key first. If both
   turns read the missing row, the loser is retried instead (*tested*).
10. Changing a column's type is never safe while nodes run.
11. A command may name one row twice, such as a transfer to the same account.
    Two writes then leave the last one. `decide` must refuse such a command;
    the old engine did it with `DuplicateWrite`.

## 3 · The turn

One PostgreSQL attempt. Admission stays as it is: one turn per key, and a
bounded number of attempts per context. There is no context-wide lock:

1. `BEGIN`, serializable, then the prelude: timeouts, `search_path`,
   `folio.turn`, the fence (section 5) and the clock.
2. Read the receipt by ID. If found, answer from it: a duplicate never loads.
3. Claim the instance row; for a delivery, take the pending row.
4. `load`, then `decide`, `evolve`, `react`. If accepted or owed, `save`.
5. Insert the receipt, but only if the turn's transaction is still the one from
   step 1. Then arm, disarm and queue. `COMMIT`.

Memory runs the same steps on a value and keeps the old value on any fault.

### 3.1 Errors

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

### 3.2 What a serializable transaction does not protect

| Mistake in a port | Outcome |
| --- | --- |
| commits early with a nested `pog.transaction` | that commit fails, because the claim points at a receipt that does not exist yet (a deferred foreign key). The turn faults |
| rolls back early in a nested transaction | the receipt is not inserted. The turn faults |
| uses another connection | not prevented. In tests, a pool of one connection makes it a fault |
| decides on a fact `load` did not read | not detected by a serial test; needs the concurrent test in section 7 |
| `save` writes something other than `after` | **silent in production**; found by `checked` |

**In both nested cases the port's own later writes escape.** The transaction is
over, so each later statement commits by itself (*tested*: a stray balance
stayed). Folio's part is safe: in a submission and in a delivery, no receipt,
claim or pending row was left, and the taken ticket was still pending.

One guard is enough: the receipt is the first thing Folio writes after the port,
every later Folio write follows it, and the deferred key holds the claim.

### 3.3 Constraints

`save` cannot refuse; `decide` refuses, from what `load` returned. A constraint
is a backstop. Breaking one, even a deferred one at `COMMIT`, answers
`Error(Constraint("accounts_balance_check"))`. The message ID is not consumed:
it works once the cause is repaired. A worker counts the fault, pauses the item
at the third, and `runtime.resume` releases it.

`SET CONSTRAINTS ALL IMMEDIATE` also trips Folio's own deferred key: name yours.

### 3.4 Rules over many instances

`load` reads the shared row, `decide` refuses, and serializable isolation orders
two turns that read it. Against `context.invariant` an operator loses three
things: a check on every writer, including one that forgot the rule (use one
shared function for the read, and a `CHECK` where SQL can state it); the
breach's name in the receipt (a typed refusal such as `Oversubscribed(5, 2)`
says more); and one place that lists the rules (use a scheduled audit query).

Concrete loss: the ledger's `reopen` reads only its own invoice, and today
`credit_limit` refuses it. It must now load the open total, or it breaks the limit.

## 4 · Folio's own tables

One schema per context, as today. Existing tables stay where they are: no copy,
dumps and roles stay per context, and contexts upgrade one at a time.

### 4.1 The migration file

```sh
gleam run -m folio/migration -- bank
# wrote priv/migrations/20261221204157-folio_bank_4.sql
gleam run -m cigogne all
```

The command needs no database. It fills the schema's name into a template and
writes a complete Cigogne file, which the application commits. It refuses to
write the same step twice. Each engine version adds one template, never edited
after release; after an upgrade of Folio the same command writes the next file.

The first file, for engine 4 (unchanged tables shortened):

```sql
--- migration:up
CREATE SCHEMA IF NOT EXISTS bank;
-- folio_versions, folio_journal, folio_instances, folio_pending, their indexes:
-- CREATE … IF NOT EXISTS, then ADD COLUMN IF NOT EXISTS for what 0.1 lacks
ALTER TABLE bank.folio_instances
  ADD COLUMN IF NOT EXISTS turn text COLLATE "C" CONSTRAINT folio_turn_recorded
    REFERENCES bank.folio_journal (id) DEFERRABLE INITIALLY DEFERRED;
CREATE TABLE bank.folio_formats (
  workflow text COLLATE "C" PRIMARY KEY, revision integer NOT NULL, shape text NOT NULL);
INSERT INTO bank.folio_formats (workflow, revision, shape)
  SELECT substr(resource, 9), -1, shape FROM bank.folio_versions
  WHERE starts_with(resource, 'machine:');
INSERT INTO bank.folio_versions (resource, shape) VALUES
  ('engine', '1'), ('engine:delivery', '2'), ('engine:retention', '1'), ('engine:turn', '1')
  ON CONFLICT (resource) DO NOTHING;
CREATE VIEW bank.folio_engine_4 AS SELECT 4 AS engine;
CREATE VIEW bank.folio_revision_0 AS SELECT true AS released;
--- migration:down
-- raises while bank.folio_journal or bank.folio_pending has rows,
-- then drops the two views and the five tables
--- migration:end
```

*Tested* with the real Cigogne: up, down and up on an empty database; up on
installations written by `125af44` and by 0.1 (`5e8e15a`); the same columns,
indexes and constraints result in all three. The down refused while receipts
existed.

**Cigogne gives 5 seconds to a whole batch.** `cigogne all` runs all consecutive
pending migrations in one transaction, and the driver closes it after 5 s
(*tested*: `Query Timeout`, nothing applied). `disable_transaction` allows a
single statement per file. Apply a long backfill in small migrations with
`cigogne up`, one at a time, or outside Cigogne.

### 4.2 Adopting an existing installation

Stop the fleet once. Then run the first file, followed by the application's
migration into its own tables:

```sql
--- migration:up
ALTER VIEW bank.folio_revision_0 RENAME TO folio_revision_1;
CREATE TABLE bank.accounts ( … );
INSERT INTO bank.accounts SELECT item, value::bigint FROM bank.balances;
```

- *Tested* from `125af44`: a handle held by the old binary got `SchemaChanged`
  on its next turn, and a new start of the old binary was refused. Old message
  IDs still answered with their old outcome.
- Typed `records` and `children` tables need no copy: write queries against them.
  Text tables are converted as above, or kept and decoded in the port.
- **Going back.** Run the application's down, then drop the two views and
  `folio_formats`, drop the `turn` column and delete the `engine:turn` row. The
  old binary then opened and served (*tested*). Writes that reached only the new
  application tables are lost unless the application's down copies them back.

### 4.3 Queries

Folio's own queries become `.sql` files with unqualified names, generated by
Squirrel and committed. At run time the prelude's `search_path` finds the
context's schema. To generate them, apply the template with the schema name
`template` to an empty database and run `ALTER DATABASE … SET search_path =
template` (*tested*). The files live in `src/folio/internal/store/sql/`, because
Squirrel's output for `internal/sql/` is the existing module `internal/sql.gleam`.

### 4.4 Grants

The owner role runs migrations. The application role (*tested*) needs `SELECT` on
`folio_versions` and the two views; `SELECT, INSERT` on `folio_journal`; `SELECT,
INSERT, UPDATE` on `folio_instances` and `folio_formats`; all four on
`folio_pending`. Pruning also needs `UPDATE` on `folio_journal`. A grant on a
view survives its renaming.

## 5 · Releases

### 5.1 The migration names the revision

The code says which revision it is written for, and the migration of the same
release moves the database there:

```gleam
context.new("inventory") |> context.revision(7)
```

```sql
--- migration:up
ALTER VIEW inventory.folio_revision_6 RENAME TO folio_revision_7;
ALTER TABLE inventory.holds ADD COLUMN channel text NOT NULL DEFAULT 'web';
--- migration:down
ALTER VIEW inventory.folio_revision_7 RENAME TO folio_revision_6;
ALTER TABLE inventory.holds DROP COLUMN channel;
```

Every turn's prelude selects `FROM inventory.folio_engine_4,
inventory.folio_revision_7`. If either name is missing, the turn answers
`SchemaChanged` before anything is loaded or taken: the ID is unused and the
ticket stays pending.

The name does the work, with no extra statement in a turn, for two reasons.
PostgreSQL looks names up in the current catalog, not in the transaction's
snapshot. And reading a view locks its name until commit, so the rename waits
for turns in flight.

| Schedule (*tested*) | Result |
| --- | --- |
| an old turn is running when the release starts | the rename waits; the turn commits at the old revision |
| a turn starts while the release is uncommitted | waits, then `SchemaChanged` |
| a handle opened before the release | `SchemaChanged` on its next turn |
| the release rolls back | the waiting turn is served |
| the bump in the code or the line in the migration is forgotten | `open` refuses |
| two releases to the same number | the second fails: `folio_revision_6` does not exist |
| down | old handles serve again |

A fence kept in a row is weaker: without a lock, the turn in the second schedule
was served at the old revision *after* the release had committed. The locks that
repair this cost too much. Median turns per second of three runs, on a workload
of small turns:

| Fence | Local socket, 8 workers | 1 ms round trip, 4 workers |
| --- | --- | --- |
| row, no lock (unsafe) | 8,208 | 481 |
| **renamed view** | 7,807 | 480 |
| row, `LOCK TABLE … ACCESS SHARE` first | 6,931 | 395 |
| row, `FOR SHARE` | 4,937 | 407 |

Local runs of one fence varied by about 40%, so the first two rows are a tie.

**Put the rename first in the migration.** Then no old turn can write after a
backfill has read. *Tested*: with the rename last, a slow old turn committed a
row that the copied table missed; with it first, none was missed. Turns wait
while the migration runs. One that waits past 5 s is `Busy` and is not counted
as a failure, because the turn itself did nothing wrong (*not yet tested*).

**Forgetting both halves is not protected.** An old and a new binary then run
side by side, and a column with a default hides it: the old binary writes rows
that ignore the new rule. Review is the only guard.

**When to bump.** For a change to a table a port uses, to a rule, or to a stored
format. Not for a new workflow, an index, or a table nobody reads yet. *Tested*:
a definition with one more workflow opened at the same revision, and old handles
kept serving. The formats of state and facts are not part of the contract.

### 5.2 Formats of stored messages

A pending command waits as text, so a new codec must still read it.
`folio_formats` holds one row per workflow with its key, command, answer and
refusal formats and the revision that wrote them. `open` compares, under the
application role:

| Stored for the workflow | `open` |
| --- | --- |
| nothing | adds the row |
| same formats | serves |
| other formats, same revision | `SchemaChanged`: bump the revision |
| other formats, another revision | decodes every pending command of the workflow. All readable: stores the new formats. One not: `Undecodable(workflow)` |

All four are *tested*. The remedy for the last is a codec that also reads the
old form (`codec.upgrade`), or the down. It is a separate table because the
application writes it, and `folio_versions` stays read-only to that role.

### 5.3 Cutover

Run the migration, start the new nodes, stop the old ones. From the migration on,
old nodes answer `SchemaChanged` and their workers halt, so service pauses until
the new nodes are up. Nothing is lost: IDs are unused and tickets stay pending.
Only the first adoption (4.2) needs the fleet stopped beforehand, because older
binaries read their fence from a row. A new engine version works the same way:
its migration file renames `folio_engine_4` to `folio_engine_5`.

## 6 · Replay and deadlines

A receipt always stores the command, the time and the outcome. Audit and
deduplication need nothing more. Evidence for replay is a choice per workflow:

```gleam
port.postgres(load:, save:)
|> port.recorded(state: codec.integer, facts: codec.unit)
```

The receipt then also stores the state and facts as loaded, a digest of the
state after, and the effects. Without it, the state needs no codec. The choice
sits on the port because a finished workflow no longer shows those two types.

`replay` answers `Reproduced` or `Diverged` only for a recorded receipt at the
same revision and formats. At another revision other rules may rightly decide
differently, so it answers `InsufficientEvidence`, as it does for a receipt that
was not recorded or is older than this change. A pruned one is `TraceExpired`.

Recorded state grows the journal: an order view took 133 bytes with 1 line and
12,073 with 200. Deadlines, slots, outlets, receivers, stable IDs and the worker
stay as they are at `820ce02`.

## 7 · Testing

A scenario is one function over any store, given the built definition:

```gleam
fn holds(s: Store(m), app: Inventory(m), pass: fn(Store(m), Int) -> Store(m)) -> Store(m)
```

`pass` moves the store's clock to a given time, since the stores differ there:
in memory it is `runtime.at`; on PostgreSQL it sleeps until the time has come,
so deadlines in a shared scenario are short. Both read "now" with `runtime.now`
(*tested* with a hold that expires).

**`runtime.checked(store)`** loads again after each `save`, in the same turn,
and faults unless the state equals `after`. Wrap the store in every test that
runs a port, on both backends; not in production, where it doubles the reads.
It does not see a fact that `load` missed or read wrongly, a mistake that `load`
and `save` share, a write to a table `load` does not read, or a race.

A race needs one concurrent test per shared rule: two turns that each fit but
together break it, held at a barrier between `load` and `save`.
`examples/src/adversity_capacity.gleam` (7 seats, 40 guests) is the model.

New library tests: every *tested* row in sections 3 to 5, and a turn that waits
past 5 s. The existing subjects stay, on ports.

**The gate** adds: `cigogne all`, all the way down, and all again; `squirrel
check`; and a comparison of released templates with their tag. Its PostgreSQL
must also listen on loopback TCP on a free port, because Squirrel connects only
by TCP.

## 8 · Plan for this repository

No release between phases. Each ends with a green gate. 72 Gleam files use a
removed module or call `inspect` or `migrate`: 37 examples, 21 in `test`, 6 in
the reservations consumer, 5 in the ledger, 2 in the pilot, 1 script.

| Phase | Work |
| --- | --- |
| **A · Port inside** | `define` takes a `Port`, and today's `storage.*` mappings return one, so both forms build side by side. `port.postgres`, `port.memory`, the receipt guard, the errors of 3.1, `checked`, `recorded`, trace version 2 |
| **B · Fence and files** | `folio/migration` and its first template; the two views; `folio_formats`; adoption from 0.1, `125af44` and the current layout, and the way back; `upgrade_safety`, rewritten for this fence from branch `task/review-contract`. Tooling for C: Squirrel and Cigogne in each `gleam.toml`, loopback TCP in the clusters of `scripts/check`, `scripts/bench` and both `run.sh`, and one generation database with every schema |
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
| declared references and their durable refusal | `links`, `order_lines`, parts of `replay_test` | a refusal from a loaded fact, and a foreign key as `Constraint` |
| declared invariants | `invariant_test`, `invariant_check`, `capped`, `crew` | load and decide, under concurrency |
| table kinds and slices checked by the compiler | table cases in `scripts/rejections` | a missing port, a foreign port and a wrong backend are rejected |
| read limits, write authority from a read | `cells_test`, `cells_check`, parts of `folio_test` | `wrote` and `checked` |
| catalog drift check, automatic tables | `catalog_checks`, `mapping_test` | the migration file and its shape |
| rollback without a schema step | `deployment`, `migrations` | the down of 5.1, and the additive case |

## 9 · Risks, and what would bring each thing back

| Risk or loss | Signal to act on | Then |
| --- | --- | --- |
| a wrong `save` is silent in production without `checked` | one mismatch found outside a test | check a sample of turns in production |
| a writer forgets a shared rule | the audit query finds a breach | a check hook on the context, after `save` |
| a write escapes after a nested transaction | one occurrence outside a test | give ports a wrapped connection that cannot open one |
| an integer reaches a query without `port.bigint` | one wrapped value, or a driver release that checks ranges | generate the check with the queries, or drop the helper |
| both halves of a release are forgotten | a stale writer in production | compare the last applied migration with the code |
| service pauses at each bump | a consumer cannot accept it | let a definition serve two revisions |
| Cigogne's 5 s limit | a migration that cannot be split | ask upstream for a timeout setting |
