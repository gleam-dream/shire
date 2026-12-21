# Storage through load and save

Folio stops modelling application data. Each workflow is given a port: `load`
the state inside the turn, `save` the new state with the change that was
decided. The owner's decision (2026-12-21):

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
means production `820ce02`. *Tested* marks what ran on a throwaway prototype
against PostgreSQL 17.11 with pog 4.1.0, Squirrel 4.7.0 and Cigogne 5.0.6: the
code in section 1 is that prototype's, with the final module names.

## 1 · Overview and two worked cases

- `decide`, `evolve` and `react` stay pure and never see a database.
- The state is one value. It includes any fact the rule needs, even one the
  workflow never writes.
- On PostgreSQL the port gets the turn's own connection. Load, decide, save,
  receipt and queued work commit together, serializable.
- In memory the port gets the application's own immutable value and returns the
  next one.
- Folio owns five small tables in one schema, `folio`. The developer owns every
  other table, its migrations and its queries.

### 1.1 The bank (`examples/src/bank.gleam`)

The rules keep today's shape; `define` takes a state codec where it took a
mapping. `alias` now refuses an unknown account from a fact it loaded, where
today a declared reference does. `transfer` has the state `#(Int, Int)`, both
balances, and the change `Int`, the amount.

```gleam
pub type Alias { Alias(owner: Option(String), account: Bool) }

pub fn alias() {
  workflow.define(assign(), state: alias_codec(),
    decide: fn(found: Alias, cmd: #(String, String), _) {
      case found {
        Alias(Some(_), _) -> Refuse("taken")
        Alias(None, False) -> Refuse("unknown account")
        Alias(None, True) -> Accept(Nil, cmd.1)
      }
    },
    evolve: fn(found, owner) { Alias(..found, owner: Some(owner)) },
    react: fn(_, _, _) { [] })
}
```

Memory port. `Books` is the application's type; Folio never looks inside it.

```gleam
pub type Books {
  Books(balances: Dict(String, Int), aliases: Dict(String, String))
}

pub fn memory_ports() -> List(Port(Memory(Books))) {
  [
    port.memory(transfer(),
      load: fn(b, c) { #(balance(b, c.0), balance(b, c.1.0)) },
      save: fn(b, s) {
        put(b, s.command.0, s.after.0) |> put(s.command.1.0, s.after.1)
      }),
    port.memory(alias(),
      load: fn(b: Books, c) {
        Alias(dict.get(b.aliases, c.0) |> option.from_result,
          dict.has_key(b.balances, c.1))
      },
      save: fn(b, s) {
        Books(..b, aliases: dict.insert(b.aliases, s.command.0, s.change))
      }),
    // deposit: one balance, the same way
  ]
}
```

PostgreSQL port. The migration is the application's, in its own schema.

```sql
CREATE SCHEMA bank;
CREATE TABLE bank.accounts (
  id text PRIMARY KEY, balance bigint NOT NULL CHECK (balance >= 0));
CREATE TABLE bank.aliases (
  alias text PRIMARY KEY, account text NOT NULL REFERENCES bank.accounts (id));
```

| File in `src/bank/sql/` | SQL | Squirrel generates |
| --- | --- | --- |
| `balance.sql` | `SELECT balance FROM bank.accounts WHERE id = $1` | `balance(db, id: String)`, `BalanceRow(balance: Int)` |
| `put_balance.sql` | `INSERT … VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET balance = excluded.balance` | `put_balance(db, String, Int)`, `Nil` |
| `alias.sql` | `SELECT account FROM bank.aliases WHERE alias = $1` | `alias(db, alias: String)`, `AliasRow(account: String)` |
| `account_exists.sql` | `SELECT EXISTS (SELECT 1 FROM bank.accounts WHERE id = $1) AS "found!"` | `account_exists(db, String)`, `AccountExistsRow(found: Bool)` |
| `put_alias.sql` | `INSERT INTO bank.aliases (alias, account) VALUES ($1, $2)` | `put_alias(db, String, String)`, `Nil` |

Each returns `Result(pog.Returned(row), pog.QueryError)`.

```gleam
fn read(db, id) -> Result(Int, Failure) {
  use row <- result.map(port.optional(sql.balance(db, id)))
  case row { Some(r) -> r.balance None -> 0 }
}
fn write(db, id, n) { port.wrote(sql.put_balance(db, id, n), 1) }

pub fn postgres_ports() -> List(Port(Postgres)) {
  [
    port.postgres(transfer(),
      load: fn(db, c) {
        use from <- result.try(read(db, c.0))
        use to <- result.map(read(db, c.1.0))
        #(from, to)
      },
      save: fn(db, s) {
        use _ <- result.try(write(db, s.command.0, s.after.0))
        write(db, s.command.1.0, s.after.1)
      }),
    port.postgres(alias(),
      load: fn(db, c) {
        use taken <- result.try(port.optional(sql.alias(db, c.0)))
        use account <- result.map(port.one(sql.account_exists(db, c.1)))
        Alias(option.map(taken, fn(r) { r.account }), account.found)
      },
      save: fn(db, s) {
        port.wrote(sql.put_alias(db, s.command.0, s.change), 1)
      }),
  ]
}
```

### 1.2 Reservations: a hold against shared stock (`inventory.gleam`)

The rule "confirmed + held ≤ stock" spans many holds. `load` reads the total;
`decide` refuses. Confirm, cancel and expire do not need the total, so they do
not read it and do not conflict with placements.

```gleam
pub type Hold { Hold(reference: String, quantity: Int, expires_at: Int, status: HoldStatus) }
pub type Usage { Usage(confirmed: Int, held: Int) }
pub type Capacity { Unread Known(stock: Option(Int), usage: Usage) }
pub type Loaded { Loaded(hold: Option(Hold), capacity: Capacity) }

// decide, for a placement
Place(_, _, reference, quantity, expires_at), Loaded(None, Known(Some(stock), used)) -> {
  let available = stock - used.confirmed - used.held
  case quantity <= available {
    True -> Accept(Placed(available - quantity), Hold(reference, quantity, expires_at, Held))
    False -> Refuse(Oversubscribed(quantity, available))
  }
}
// evolve: a new hold also counts in the usage that was loaded
let capacity = case before {
  Loaded(None, Known(stock, used)) ->
    Known(stock, Usage(..used, held: used.held + next.quantity))
  _ -> before.capacity
}
Loaded(Some(next), capacity)
```

```sql
CREATE SCHEMA inventory;
CREATE TYPE inventory.hold_status AS ENUM ('held', 'confirmed', 'released', 'expired');
CREATE TABLE inventory.skus (sku text PRIMARY KEY, stock bigint NOT NULL CHECK (stock >= 0));
CREATE TABLE inventory.holds (
  sku text NOT NULL REFERENCES inventory.skus (sku), hold_id text NOT NULL,
  reference text NOT NULL, quantity bigint NOT NULL CHECK (quantity > 0),
  expires_at bigint NOT NULL, status inventory.hold_status NOT NULL,
  PRIMARY KEY (sku, hold_id));
```

```sql
-- usage.sql. sum(bigint) is numeric, which Squirrel reads as Float: cast back.
SELECT coalesce(sum(quantity) FILTER (WHERE status = 'confirmed'), 0)::bigint AS "confirmed!",
       coalesce(sum(quantity) FILTER (WHERE status = 'held'), 0)::bigint AS "held!"
FROM inventory.holds WHERE sku = $1
-- set_hold_status.sql
UPDATE inventory.holds SET status = $3 WHERE sku = $1 AND hold_id = $2
```

Squirrel turns the enum into `HoldStatus { Held Confirmed Released Expired }`,
and gives `usage(db, sku) -> UsageRow(confirmed: Int, held: Int)`,
`set_hold_status(db, sku, hold_id, status: HoldStatus)`.

```gleam
pub fn load(db, c: HoldCommand) -> Result(Loaded, Failure) {
  use hold <- result.try(port.optional(sql.hold(db, c.sku, c.hold)))
  let hold = option.map(hold, from_row)
  case c {
    Place(..) -> {
      use sku <- result.try(port.optional(sql.sku(db, c.sku)))
      use used <- result.map(port.one(sql.usage(db, c.sku)))
      Loaded(hold, Known(option.map(sku, fn(r) { r.stock }),
        Usage(used.confirmed, used.held)))
    }
    Confirm(..) | Cancel(..) | Expire(..) -> Ok(Loaded(hold, Unread))
  }
}

pub fn save(db, s: Step(HoldCommand, Loaded, Hold)) -> Result(Nil, Failure) {
  let h = s.change
  case s.before.hold {
    None -> sql.place_hold(db, s.command.sku, s.command.hold, h.reference,
      h.quantity, h.expires_at, to_sql(h.status))
    Some(_) -> sql.set_hold_status(db, s.command.sku, s.command.hold, to_sql(h.status))
  }
  |> port.wrote(1)
}
```

The memory port keeps `Shelf(skus: Dict(String, Int), holds: Dict(#(String,
String), Hold))` and computes the same `Usage` by folding over the SKU's holds.

### 1.3 Reservations: an order with lines (`orders.gleam`)

The change already carries only the lines that changed, so `save` writes only
those. `lines.sql` ends in `ORDER BY sku`: a list in the state needs one order.

```gleam
pub fn save(db, s: Step(OrderCommand, View, Change)) -> Result(Nil, Failure) {
  let id = s.command.order
  let order = s.change.order
  use status <- result.try(tag(order_statuses, order.status))
  use _ <- result.try(port.wrote(
    sql.put_order(db, id, order.customer, order.expires_at, status), 1))
  use #(sku, line) <- list.try_each(s.change.lines)
  use status <- result.try(tag(line_statuses, line.status))
  port.wrote(sql.put_line(db, id, sku, line.quantity, status), 1)
}
// memory: Desk is Dict(String, View)
load: fn(desk, c) { dict.get(desk, c.order) |> result.unwrap(View(None, [])) },
save: fn(desk, s) { dict.insert(desk, s.command.order, s.after) }
```

*Tested*: this consumer's `evolve` must change. Today `merge` only updates lines
already in the view, so a newly placed order evolves to a view with no lines.
Nothing reads that value today. Here it would be saved in memory, and the
conformance check (section 7) rejects it on both stores.

## 2 · Public API after the change

```gleam
// folio/workflow: the mapping argument becomes a codec
pub fn define(address: Address(c, a, r), state state: Codec(s),
  decide decide: fn(s, c, Int) -> Decision(a, d, r),
  evolve evolve: fn(s, d) -> s,
  react react: fn(s, d, Int) -> List(Effect)) -> Workflow(c, s, d)

// folio/port (new)
pub type Step(c, s, d) { Step(command: c, before: s, change: d, after: s) }
pub opaque type Failure
pub fn memory(workflow: Workflow(c, s, d), load load: fn(db, c) -> s,
  save save: fn(db, Step(c, s, d)) -> db) -> Port(Memory(db))
pub fn postgres(workflow: Workflow(c, s, d),
  load load: fn(pog.Connection, c) -> Result(s, Failure),
  save save: fn(pog.Connection, Step(c, s, d)) -> Result(Nil, Failure)) -> Port(Postgres)
pub fn rows(Result(pog.Returned(a), pog.QueryError)) -> Result(List(a), Failure)
pub fn optional(Result(pog.Returned(a), pog.QueryError)) -> Result(Option(a), Failure)
pub fn one(Result(pog.Returned(a), pog.QueryError)) -> Result(a, Failure)
pub fn wrote(Result(pog.Returned(a), pog.QueryError), rows: Int) -> Result(Nil, Failure)
pub fn unexpected(reason: String) -> Failure    // a row the port cannot read

// folio/context
pub fn revision(builder: Builder(r), revision: Int) -> Builder(r)

// folio/runtime
pub fn memory(definition, db: db, ports: List(Port(Memory(db)))) -> Result(Store(Memory(db)), Fault)
pub fn open(definition, pool, ports: List(Port(Postgres))) -> Result(Store(Postgres), Fault)
pub fn activate(definition, pool) -> Result(Nil, Fault)
pub fn data(store: Store(Memory(db))) -> db

// folio/conformance (new)
pub fn checked(store: Store(m)) -> Store(m)
pub fn same(left: Store(a), right: Store(b), ids: List(String)) -> Result(Nil, Difference)
```

`storage`, `columns` and `data` go; `codec` is unchanged.

| Module | Keeps | Loses | Gains |
| --- | --- | --- | --- |
| `workflow` | `at`, `under`, `apart`, effects, outlets, `Accept`/`Owe`/`Refuse` | `storage.Mapping` in `define` | `state: Codec(s)` |
| `context` | `new`, `rooted`, `workflow`, `build` | `invariant`; problems `InvalidParent`, `Unguarded`, `UndeclaredGuard`, `GuardFormat` | `revision` |
| `runtime` | submit, ready, deliver, audit, replay, backlog, resume, workers, connect, pruning | `migrate`, `inspect` | `activate`, `data`, ports at `open`/`memory` |
| `error` | the rest of `Fault`, `Declined` | `ReadLimit`, `MissingRow`, `StaleWrite`, `DuplicateWrite` | `Port(workflow, reason)` |
| `simulation` | everything, over `Store(Memory(db))` | — | a `db` type parameter |

- `Outcome` replaces `ReferenceViolation` and `InvariantViolation` with one
  constructor, `Discarded(rule: String)`. Only old journal rows produce it. It
  can go when no installation holds such a row.
- `Replay` loses `ReferenceViolated`.
- `open` and `memory` return `Unbound(name)` if a workflow has no port, so a
  missing port fails at start.
- The application reads its own tables with its own queries. `inspect` has no
  replacement on PostgreSQL.

## 3 · The turn

PostgreSQL, one attempt; admission stays per key, with no context-wide lock:

1. `BEGIN`, `SET TRANSACTION ISOLATION LEVEL SERIALIZABLE`, then the prelude:
   timeouts, `folio.turn`, the fence (section 5) and the clock.
2. Read the receipt by ID. If found, answer from it: a duplicate never loads.
3. Claim the instance row; for a delivery, take the pending row.
4. `load`, then `decide`, `evolve`, `react`.
5. If accepted or owed, `save`. Then arm, disarm and queue.
6. Insert the receipt, always last. `COMMIT`.

Memory runs the same steps on a value and keeps the old value on any fault.
There is still no isolation switch. The prelude sets `enable_seqscan` off for
the turn (section 4.1), which also applies to the port's queries: PostgreSQL
then uses an index wherever one exists.

### 3.1 Errors through the port

`Failure` is opaque, and only `rows`, `optional`, `one`, `wrote` and
`unexpected` make one. The first four send the error through today's
classification in `internal/sql.gleam`:

| What happened in `load` or `save` | Result |
| --- | --- |
| 40001, 40P01, 55P03 | raised as Folio's private signal and retried; then `Busy` |
| connection lost, query timeout, 08, 57P0 | the same; after `COMMIT` was sent, `Uncertain` |
| constraint | `Constraint(name)` |
| other SQLSTATE | `Storage(sqlstate)` |
| wrong number of rows, unreadable row | `Port(workflow, reason)` |

**Case: a swallowed failure.** `save` ignores an `Error` from one query and
returns `Ok(Nil)`. PostgreSQL has already aborted the transaction, so the
receipt insert fails with 25P02 and nothing commits (*tested*). The caller gets
`Storage("25P02")`. It is not retried: retrying would hide a repeatable bug
behind `Busy`. If the swallowed error was a serialization failure, the caller
sees 25P02 instead of a retry; using the helpers avoids this.

### 3.2 What a serializable transaction does not protect

| Mistake in a port | Outcome |
| --- | --- |
| `decide` reads the database | cannot happen: it never gets a connection |
| commits the turn early with a nested `pog.transaction` | prevented: the claim refers to a receipt that does not exist yet, by a deferred foreign key, so that commit fails and rolls back (*tested*) |
| rolls back early in a nested transaction, then goes on | detected: `folio.turn` is gone, the receipt inserts no row, the turn faults with `Port`. **Any write made after that rollback has already committed on its own** (*tested*: a stray balance stayed) |
| loads or saves through another connection | not prevented. In tests, a pool of one connection turns it into a fault (*tested*) |
| decides on a fact `load` did not read, such as a hold without its usage | not detected by a serial test; needs the concurrent test in section 7 |
| `save` writes something other than `after` | detected in a checked store: `load` again must equal `after` (*tested*) |

Rule for the documentation: never open a transaction in a port. pog gives a
nested call the plain `begin`/`commit`/`rollback` of the same connection.

### 3.3 Constraints in the application's schema

`save` cannot refuse. A refusal is a decision, and decisions are made in
`decide` from what `load` returned. A constraint is a backstop, and breaking it
is a fault:

- **Caller.** `Error(Constraint("accounts_balance_check"))`. A deferred
  constraint that fails at `COMMIT` gives the same answer (*tested*).
- **Message ID.** Not consumed; nothing was recorded. The same ID works once the
  cause is repaired.
- **Worker.** Counted, with reason `constraint <name>`. The third failure pauses
  the item; `runtime.resume` releases it after repair.
- **Races.** If both turns read the missing row, the loser gets 40001 and is
  retried. A duplicate-key fault therefore means `load` did not read that row
  (*tested*).

R1 was an old binary turning a newer release's foreign key into a fault while
its declared model said it could not happen. Folio no longer declares references,
so the two cannot disagree, and the ticket stays pending. What remains is an
ordinary cutover problem (section 5). Set only named constraints immediate:
`SET CONSTRAINTS ALL IMMEDIATE` also trips Folio's own deferred key.

### 3.4 State size

A receipt stores the state as loaded, plus a digest of the state after. Encoded
size of an order view (*tested*): 133 bytes with 1 line, 373 with 5, 3,073 with
50, 12,073 with 200. For a large aggregate, load what the command needs:
`Usage` is two integers however many holds the SKU has, and `Unread` says in the
type that a fact was not read. Split an instance that really owns thousands of
rows. `runtime.prune_traces` works as today: a pruned turn keeps its receipt and
replays as `TraceExpired`.

### 3.5 Rules over many instances

Capacity and credit limits use one pattern: `load` reads the shared rows,
`decide` refuses, and serializable isolation orders two turns that read the same
total. Against `context.invariant` an operator loses:

| Lost | What to do instead |
| --- | --- |
| every writer is checked, including one that forgot the rule | one shared function for the read and one for the rule; a `CHECK`, trigger or exclusion constraint where SQL can state it |
| the breach has a name in the receipt | a typed refusal such as `Oversubscribed(5, 2)`, which says more |
| one place that lists the rules | a scheduled audit query |

```sql
SELECT s.sku FROM inventory.skus s JOIN inventory.holds h USING (sku)
WHERE h.status IN ('held', 'confirmed') GROUP BY s.sku, s.stock HAVING sum(h.quantity) > s.stock;
```

Concrete loss: the ledger's `reopen` workflow reads only its own invoice. Today
`credit_limit` refuses it. After this change it breaks the limit unless `reopen`
loads the open total.

## 4 · Folio's own tables

### 4.1 One schema, `folio`

| | One schema, rows keyed by context | One schema per context (today) |
| --- | --- | --- |
| Migration | one static file | a template per context name |
| Squirrel | static, checked queries | needs `search_path` on each turn, and one schema to generate against |
| Adoption | copy rows once | rename in place |
| Isolation by database role | no: a role that reads one journal reads all | yes, by schema grants |
| False conflicts between contexts, 8 clients (*tested*) | 19–69% while tables are nearly empty and scanned; about 2% with `enable_seqscan` off; 0.003–0.015% once grown | 0% |

Chosen: one schema. It is the only one that keeps both tools simple. The two
costs have signals in section 9. A database holds one installation of a context;
tests that want two use two databases.

### 4.2 Migration (`priv/migrations`, frozen once released; *tested*)

```sql
CREATE SCHEMA folio;
CREATE TABLE folio.engine (single boolean PRIMARY KEY DEFAULT true CHECK (single), version integer NOT NULL);
INSERT INTO folio.engine (version) VALUES (3);
CREATE TABLE folio.contexts (
  name text COLLATE "C" PRIMARY KEY, revision integer NOT NULL CHECK (revision >= 0),
  contract text NOT NULL, manifest text NOT NULL, open boolean NOT NULL);
CREATE TABLE folio.journal (
  context text COLLATE "C" NOT NULL, id text COLLATE "C" NOT NULL,
  owner text NOT NULL, machine text NOT NULL, command text NOT NULL,
  moment bigint NOT NULL, result text NOT NULL, detail text NOT NULL,
  trace json NOT NULL, recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY (context, id));
CREATE INDEX journal_trace_age ON folio.journal (context, recorded_at, id) WHERE trace::text <> 'null';
CREATE TABLE folio.instances (
  context text COLLATE "C" NOT NULL, owner text COLLATE "C" NOT NULL,
  turn text COLLATE "C", PRIMARY KEY (context, owner),
  CONSTRAINT folio_turn_recorded FOREIGN KEY (context, turn)
    REFERENCES folio.journal (context, id) DEFERRABLE INITIALLY DEFERRED);
CREATE TABLE folio.pending (
  context text COLLATE "C" NOT NULL, id text COLLATE "C" NOT NULL,
  due bigint NOT NULL, machine text COLLATE "C" NOT NULL,
  command text COLLATE "C" NOT NULL, slot text COLLATE "C",
  available bigint NOT NULL DEFAULT 0, failures integer NOT NULL DEFAULT 0,
  paused boolean NOT NULL DEFAULT false, reason text NOT NULL DEFAULT '',
  PRIMARY KEY (context, id), UNIQUE (context, slot));
CREATE INDEX pending_due ON folio.pending (context, due, id);
```

- An application takes it in with `gleam run -m cigogne include --name folio`,
  which writes one new file into the application's `priv/migrations`, then
  `cigogne all`. An upgrade of Folio is a new library migration and the same two
  commands.
- Cigogne takes no lock of its own. The release step holds a session advisory
  lock around `cigogne all`.
- No library migration uses `disable_transaction`; none is edited after release,
  because Cigogne refuses an applied file whose hash changed.

### 4.3 Queries

Static `.sql` files under `src/folio/internal/sql/`, generated by Squirrel and
committed. `SET TRANSACTION ISOLATION LEVEL SERIALIZABLE` stays a literal, since
it returns nothing to type. Squirrel has no nullable parameters, so a query that
takes an optional slot becomes two (`queue.sql`, `arm.sql`). The guarded receipt:

```sql
INSERT INTO folio.journal (context, id, owner, machine, command, moment, result, detail, trace)
SELECT $1, $2, $3, $4, $5, $6, $7, $8, $9::text::json
WHERE current_setting('folio.turn', true) = 'on'
```

### 4.4 Adopting an existing installation

With the fleet stopped, the application's first migration after `include`
(*tested* on an installation seeded by the `125af44` binary):

```sql
ALTER TABLE bank.folio_versions  RENAME TO folio_versions_adopted;
ALTER TABLE bank.folio_instances RENAME TO folio_instances_adopted;
ALTER TABLE bank.folio_journal   RENAME TO folio_journal_adopted;
ALTER TABLE bank.folio_pending   RENAME TO folio_pending_adopted;
INSERT INTO folio.journal (context, id, owner, machine, command, moment, result, detail, trace, recorded_at)
SELECT 'bank', id, owner, machine, command, moment, result, detail, trace, recorded_at
FROM bank.folio_journal_adopted;
INSERT INTO folio.pending (context, id, due, machine, command, slot, available, failures, paused, reason)
SELECT 'bank', id, due, machine, command, slot, available, failures, paused, reason
FROM bank.folio_pending_adopted;
```

- **Old binaries stop.** After the rename a held old handle and an old `open`
  both got `SchemaChanged`, and an old `migrate` failed with 42P01 (*tested*).
- **IDs survive.** Duplicates of old messages still answer. Outlet IDs do not
  change if the context keeps its old schema name. Instances are not copied;
  they are claimed again on first use.
- **0.1 baseline.** Run the `125af44` release's `migrate` first. Its tables lack
  columns this copy reads, so skipping that step should fail and roll back; not
  yet tested.
- **Application data stays where it is.** Typed `records` and `children` tables
  need no copy: write queries against them. A text table is converted in the
  same migration (`INSERT INTO bank.accounts SELECT item, value::bigint FROM
  bank.balances`), or kept, with the port decoding `value` with the same codec.
- **Rollback.** Stop the fleet, copy journal and pending rows written since back
  into the `_adopted` tables, and rename them. The old release reads those
  receipts but cannot replay the new traces. Not yet tested; phase 1 tests it.
- Drop the `_adopted` tables in a later migration, when rollback is ruled out.

### 4.5 Grants (*tested* for submit; the refusal to prune too)

| Role | Folio tables |
| --- | --- |
| owner | runs migrations and `activate` |
| application | `USAGE` on `folio`; `SELECT` on `engine`, `contexts`; `SELECT, INSERT` on `journal`; `SELECT, INSERT, UPDATE` on `instances`; all four on `pending` |
| maintenance | also `UPDATE` on `journal`, for pruning |

## 5 · Contract, activation, fencing, cutover

The write contract is what Folio still owns: the engine version; per context its
rule revision, and each workflow's name, key format and command, answer, refusal
and state codec formats, and its outlets. `manifest` holds that text for people,
`contract` its digest. Application tables are not in it.

Every turn's prelude returns one more column (*tested*):

```sql
coalesce((SELECT c.open AND c.revision = $2 AND c.contract = $3
          FROM folio.contexts c WHERE c.name = $1), false)
  AND (SELECT version FROM folio.engine) = $4 AS "serving!"
```

False means `SchemaChanged` before anything is loaded or taken. The ID is unused
and the ticket stays pending. It costs no extra round trip.

**A release that changes a table or a rule** does two things (*tested* through
Cigogne, both directions). It bumps
`context.revision(7)`, and its migration closes the context in the same
transaction as the DDL:

```sql
--- migration:up
UPDATE folio.contexts SET open = false WHERE name = 'inventory';
ALTER TABLE inventory.holds ADD COLUMN channel text NOT NULL DEFAULT 'web';
--- migration:down
ALTER TABLE inventory.holds DROP COLUMN channel;
UPDATE folio.contexts SET open = false, revision = 5 WHERE name = 'inventory';
```

`activate` is one statement, run by the owner role after `cigogne all`:

```sql
INSERT INTO folio.contexts AS c (name, revision, contract, manifest, open)
VALUES ($1, $2, $3, $4, true)
ON CONFLICT (name) DO UPDATE SET revision = excluded.revision,
  contract = excluded.contract, manifest = excluded.manifest, open = true
WHERE NOT c.open AND excluded.revision > c.revision;
```

| Stored | Definition | Result (*tested*) |
| --- | --- | --- |
| nothing | any | installed, open |
| open, same contract | same | no row changed; read back as `Ok(Nil)` |
| open | different | `SchemaChanged`: no migration closed it |
| closed at 6 | 7 | open at 7 |
| closed at 6 | 6 | `SchemaChanged`: the bump was forgotten |
| closed at 5 by `down` | 6 | open at 6: rollback |

`activate` also refuses while pending work names a workflow the new definition
lacks.

**If the developer forgets:**

| Forgotten | What happens |
| --- | --- |
| the bump only | `activate` refuses; the release stops before it serves |
| the close only | `activate` refuses, because the context is open with another contract |
| both | nothing fences. The old binary keeps running its SQL. Either that SQL fails (a dropped column gives `Storage("42703")`), with the ID unused and the item paused at the third failure; or, as with `channel` above, it still runs and **writes rows that ignore the new rule** |

For the last row, the gate runs one check: every application migration contains
either `folio.contexts` or the comment `-- folio: compatible`. The developer has
to choose. A new index is compatible.

**Cutover.** (1) Stop writers and workers. (2) Take the advisory lock and run
`cigogne all`. (3) `activate`. (4) Start the new fleet. Step 1 is required: the
fence is read in each turn's snapshot, so a turn already past its prelude is not
stopped by it.

## 6 · Replay, delivery, deadlines

A new trace is `{"v": 2, "state": <format>, "before": <text>, "after": <sha256>,
"effects": […]}`. The command, time and outcome are already in the receipt.
Replay decodes `before`, runs `decide`, `evolve` and `react`, and compares
outcome, digest and effects.

| Trace | `replay` |
| --- | --- |
| version 2, same state format | `Reproduced` or `Diverged` |
| version 2, another state format | `InsufficientEvidence` |
| no version: anything recorded before this change | `InsufficientEvidence`; still readable with `audit` |
| pruned | `TraceExpired` |

The change has no codec, so replay does not compare it: a difference shows only
if it reaches the state, the answer or an effect. R3 closes, because the evidence
is the state the decision saw.

Deadlines, slots, outlets, receivers, stable IDs, isolated lanes and the worker
stay as they are at `820ce02`. A `Port` fault is counted like any other bug;
`SchemaChanged` halts the worker.

## 7 · Testing

A scenario is one function over any store:
`fn holds(store: Store(m)) -> Store(m)`. An application runs it twice.

```gleam
let memory = holds(conformance.checked(memory_store))
let postgres = holds(conformance.checked(postgres_store))   // pool_size(1)
let assert Ok(Nil) = conformance.same(memory, postgres, ["h1", "h2", "h3"])
```

`checked` adds three checks to each turn and reports any failure as a `Port`
fault: after `save`, `load` in the same transaction equals `after`; the turn's
transaction is still open after `load` and after `save`; replaying the turn at
once reproduces it. `same` compares each receipt's workflow, instance, command,
outcome, state before, digest after and effects, ignoring times.

Neither finds a fact that was never loaded. That needs one concurrent test per
shared rule: two turns that each fit but together break it, held at a barrier
between `load` and `save`. `examples/src/adversity_capacity.gleam` (7 seats, 40
guests) is the existing model.

**The library's own tests** keep submit, duplicates, admission, contention,
deadlines, delivery, restart, network, replay and simulation, on ports. New: each
row of the tables in 3.1, 3.2 and 5; adoption from `125af44`, and from 0.1
through it; adoption rollback; a grants test.

**The gate** keeps its order and adds: `cigogne all`, all the way down, and all
again; `squirrel check` against that database; a comparison of released library
migrations with their tag; and the comment check from section 5. Its PostgreSQL
must also listen on loopback TCP, on a free port, because Squirrel connects only
by TCP. Squirrel scans `src`, `test` and `dev` for `sql` directories, so test
fixtures are checked too.

## 8 · Migration plan for this repository

No release is published between phases. Each phase ends with a green gate. 72
Gleam files import a removed module or call `inspect` or `migrate`: 37 examples,
21 in `test`, 11 in the consumers, 2 in the pilot, 1 script.

| Phase | Work | Ends with |
| --- | --- | --- |
| 1 · Folio's tables | `folio` schema, Squirrel queries, `contexts`, `activate`, the fence, TCP cluster, adoption and its rollback. Today's mapping still works; `migrate` creates only application tables | full gate; adoption from `125af44` and 0.1; `upgrade_safety` (branch `task/review-contract`) with its `activate` helper calling the real one |
| 2 · Ports | `folio/port`, `folio/conformance`, trace version 2. The new `define` lands beside today's, renamed `workflow.mapped` for this phase only. Move quickstart, bank and the reservations consumer | gate; both stores agree under `checked` |
| 3 · Conversion | remaining examples, pilot, ledger consumer (`credit_limit` becomes load and decide), tests, `scripts/previous.gleam` | nothing uses `mapped` |
| 4 · Removal | delete `storage`, `columns`, `data`, `internal/records`, `rows`, `fields`, the catalog check, invariants and `mapped`. Rewrite `scripts/rejections`, README, DESIGN, OPERATIONS, FAILURES; delete MAPPINGS | gate, qualify, a fresh `scripts/bench overhead` in RESULTS |

**Retired guarantees**, with the tests that covered them:

| Retired | Why | Tests |
| --- | --- | --- |
| declared references and their durable refusal | schema is the developer's | `links`, `order_lines`, parts of `replay_test` |
| declared invariants | the same; section 3.5 | `invariant_test`, `invariant_check`, `capped`, `crew` |
| table kinds and slices checked by the compiler | no tables in the API | table cases in `scripts/rejections` |
| read limits, `protect`, write authority from a read | SQL is the developer's | `cells_test`, `cells_check`, parts of `folio_test` |
| catalog drift check and automatic table creation | Cigogne and Squirrel | `catalog_checks`, `mapping_test` |
| an additive migration that keeps old handles serving | one contract, one cutover; `-- folio: compatible` covers the harmless case | parts of `migrations`, `deployment` |
| rollback without a schema step | `down` moves the revision | `deployment` |
| several installations of a context in one database | rows are keyed by context name | per-schema fixtures; use databases |

## 9 · Risks, and what would bring each thing back

| Risk or loss | Signal to act on | Then |
| --- | --- | --- |
| a writer forgets a shared rule | the audit query finds a breach in production, or two applications write the same guard | a post-save check hook on the context |
| a write escapes after a nested rollback | one occurrence outside a test | give ports a wrapped connection that cannot open a transaction |
| both the bump and the close are forgotten | a stale writer in spite of the gate check | record the applied Cigogne version in the contract |
| roles can read each other's journals | two parties who must not see each other's data share a database | separate databases, or row policies |
| shared indexes become hot | one context measurably slows another | partition by context |
| traces grow with the state | journal growth forces pruning before audits are finished | record only the digest for chosen workflows |
| a stop is needed for each contract change | a consumer cannot accept the pause | a drain barrier in the prelude |

Unproven until phase 1: the cost of a turn. The prototype's throughput was
similar with one schema and several, but it was not the full engine.

## 10 · Question for the owner

**Is it acceptable that a database role which can read one context's journal can
read every context's journal in that database?**

Case: `inventory` and `orders` run as two services with two roles in one
database. An order's command holds the customer's name. Today the inventory role
has no access to the `orders` schema. With one `folio` schema it can read
`folio.journal`, so it can read those names. The contexts' own tables stay
separate either way.

| Option | Gives | Costs |
| --- | --- | --- |
| A. Accept it; contexts that must not see each other use separate databases, as the reservations consumer already does | one migration, static queries | a second database where separation matters |
| B. Row policies on the four tables, by role | separation in one database | a role per context, policies to maintain, a cost per turn not yet measured |
| C. One schema per context, as today | separation by schema grants | a migration template per context; queries that depend on `search_path` |

Recommendation: A. B can be added later without moving data.
