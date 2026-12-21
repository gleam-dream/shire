# Folio design and safety boundary

This document states what Folio guarantees, where the guarantees stop, and
why. The code is the authority; file paths point to it.

## What a workflow owns

A context owns its tables and its workflows. On PostgreSQL a context is one
schema, and the library owns every transaction in it. A workflow owns the
meaning of its address: the command it accepts, its answer and refusal
types, and its deadline slots. Two workflows can write the same row, because
one transaction covers every read and write that informs a decision. Each
workflow must still preserve the domain rule when run by itself, unless the
context declares the rule as an invariant.

An address derives an instance from each command. In a rooted context, `at`
keys the instance by the root and `under` by the root and a second
component. `apart` keys it by any identity, with or without a root. The
instance is the workflow name and the canonical encoded key. Turns of one
instance are serialized. An `under` instance does not lock its root
instance; it can `data.protect` a root fact. There is no implicit lock
hierarchy and no tenant access control.

Keep table handles private to the context module and export typed reads,
such as `data.reader(table)` or a function that loads two transfer legs. A
module that receives only a reader sees plain values. A module that receives
a table can load, and through the cell propose a write to, any row of it.

### How a workflow reaches its data

`workflow.define` takes a [`Port`](src/folio/port.gleam) for the
definition's backend. There are two ways to make one:

- **A written port.** `port.postgres(load:, save:)` is given the turn's own
  connection and reads and writes tables the application owns.
  `port.memory(load:, save:)` does the same over a value of the
  application's own type. `load` returns the state the workflow changes and
  the facts it only reads; `save` is given the command, the state before,
  the change and the state after. See [Written ports](#written-ports).
- **A table mapping** (`storage.value`, `storage.rows`,
  `storage.document`), over tables declared in the context, which Folio
  creates, reads and writes. **This form is temporary.** It is kept so that
  workflows can be converted one at a time, and a definition can hold both
  kinds. It leaves with `folio/storage`, `folio/data` and `folio/columns`,
  context invariants, generated references, `runtime.migrate` and
  `runtime.inspect` (phase D of [STORAGE.md](STORAGE.md)). Everything below
  about declared tables, cells, invariants and generated foreign keys is
  about mapped workflows only.

`examples/src/bank.gleam` is a written example with both ports.

## Transaction guarantees

A turn is one call to `runtime.submit` or one delivery of queued work. On
PostgreSQL ([`internal/postgres.gleam`](src/folio/internal/postgres.gleam),
[`internal/sql.gleam`](src/folio/internal/sql.gleam)) a committed turn
guarantees:

- **Atomicity.** The domain edits or the port's writes, the receipt with its
  trace, the instance revision, the consumption of the incoming work item, and
  every queued, replaced or cancelled work item commit in one transaction, or
  none does.
- **Serializability.** The transaction runs at `SERIALIZABLE`. Every read the
  decision used, including absent rows, empty groups and counts, is part of
  it. Committed turns have a serial order consistent with what each one
  read. PostgreSQL aborts one of two turns whose reads and writes cannot be
  ordered; Folio retries it on fresh reads.
- **Idempotency.** A message ID is unique within the context. If a receipt
  for the ID exists with the same destination, instance and canonical
  command, the recorded outcome is returned and the rule does not run again,
  even if the facts have changed since. A different command or destination
  under the same ID is `ReusedId`. Deliveries are keyed by the work item ID.
- **Durable refusals.** `Refuse(reason)` commits the refusal, the reads, the
  instance revision and the consumption of incoming work. It commits no
  domain edits and no effects.
- **Durable reference violations.** If a generated foreign key fails, the
  turn commits `ReferenceViolation(table)`, consumes incoming work and
  discards every domain edit and effect. The trace keeps the discarded
  proposal as evidence; it is never applied or delivered.
- **Faults commit nothing.** Every other error rolls back. The message ID
  stays unused, except after `Uncertain`, where the commit may have happened.
- **Replay.** The receipt of a `recorded` port holds the state and facts it
  loaded, and that of a mapped turn every read and its result. `replay`
  recomputes the decision from those, never from present rows, and compares
  the complete result. See [Replay](#replay).
- **Stamped time.** The database gives the turn its time (see
  [Time](#time)). The decision sees it as `now` and the receipt records it.
  The delivery worker selects a page of due items in a read transaction of
  its own (the poll); each item is then taken by its own turn, which checks
  again, against that turn's time, that the item is still pending and due.
  An item can therefore go between the poll and the take: the turn then
  finds it `Obsolete` or `TooEarly` and the worker moves on.

`runtime.inspect` runs a read in its own serializable transaction and records
nothing. An outlet's receiver runs outside any transaction.

The memory store gives the same outcomes for a serial history. It has no
concurrency, retries, admission or quarantine.

### The safety boundary

These guarantees hold for cooperative code. Folio cannot check that:

- callbacks are pure, except that a written port reads and writes through
  the connection it is given. Otherwise do not perform I/O, read the clock,
  draw random numbers or keep hidden caches in a load, projection, rule,
  save or codec.
  Folio runs them again on every retry and on replay. Use command fields,
  transactional reads and the turn's `now`.
- nothing else writes the schema. Keep other writers out, restrict roles
  (see [OPERATIONS.md](OPERATIONS.md#database-roles)), and do not import a
  separate SQL client into rule code.
- a rule is correct, or complete with respect to the rows it should read. A
  cross-row rule holds only if every workflow that can break it reads the
  rows it depends on, or the context declares it as an invariant and guards
  every table that can break it.
- a new release behaves like the old one under an unchanged contract. Only
  shapes are compared.
- an external system honours an idempotency key.

### Written ports

On PostgreSQL a port runs inside the turn's transaction, on its connection
([`internal/port.gleam`](src/folio/internal/port.gleam)). `load` and `save`
may run several times for one turn. A duplicate never loads, and a refusal
never saves. The rules for a port's author are in the documentation of
[`folio/port`](src/folio/port.gleam).

What a port's failure becomes:

| What happened in a port | Result |
| --- | --- |
| 40001, 40P01 or 55P03 | The attempt is retried; then `Busy`. |
| The same behind a `let assert`, or before another exception | The same: Folio recognises the error. |
| A lost connection | Retried; then `Busy`. While COMMIT is outstanding, `Uncertain`. |
| The turn holds its connection for five seconds, when the driver closes it | `Storage("57014")`, not retried. The driver reports it like any closed socket; Folio tells them apart by the time since checkout. |
| A constraint, checked at once or at COMMIT | `Constraint(name)`. The message ID stays unused. |
| Another SQLSTATE | `Storage(sqlstate)` |
| A wrong number of rows, an integer out of range, a value the driver cannot read or write, a parameter PostgreSQL does not expect | `Port(reason)` |
| A row that does not decode | `Corrupt("sql row")` |
| Any other exception | Rolls back; `submit` raises it to its caller, the worker counts `CallbackFailed`. |
| A failure that `rows`, `optional`, `one`, `wrote`, `bigint` or `integer` made and the port dropped | The turn ends with that failure all the same. |
| A raw query error that the port dropped | The aborted transaction refuses the next statement: `Storage("25P02")`. |

`save` cannot refuse; `decide` refuses, from what `load` returned. A
constraint is a backstop. The driver silently wraps an integer that does not
fit its column, so every integer parameter goes through `port.bigint` or
`port.integer`.

What the transaction does not protect:

| Mistake in a port | Outcome |
| --- | --- |
| It commits early, with a nested `pog.transaction` | That commit fails: the claim names a receipt that does not exist yet, by a deferred foreign key. The turn ends with `Port(reason)`. |
| It rolls back early in a nested transaction | The receipt is not inserted, because the setting that marks the turn's transaction is gone. The turn ends with `Port(reason)`. |
| It uses another connection | Not prevented. On a pool of one connection the turn is `Busy`. |
| It decides on a fact `load` did not read | Not detected, except by a concurrent test. |
| `save` writes something other than the evolved state | Silent. `runtime.checked` finds it. |

In both nested cases the turn's transaction is over, so **the port's own
later writes commit by themselves and stay**. Folio's part is safe: no
receipt, claim or pending row is left, and a taken ticket is still pending.

`runtime.checked(store)` loads again after each `save`, in the same turn, and
ends the turn with `Port(reason)` unless the state equals the evolved one. It
is for tests: it doubles the reads. It does not see a fact that `load` read
wrongly, a mistake that `load` and `save` share, a write to a table `load`
does not read, or a race.

While both forms exist, a written port's turn checks no context invariant and
no generated reference, whatever tables it writes: those see only the edits of
mapped turns.

`test/port_check.gleam` covers each row of the first table and the nested,
other-connection and wrong-save rows of the second. The loss of a connection
while COMMIT is outstanding is covered for mapped turns, which share that
code (`examples/src/faults.gleam`).

### Context invariants

Temporary, with the table mappings. A rooted context can declare a rule over
shared rows once, with `context.invariant`: a name, a read of one root
(`over`), a pure check (`holds`) and guards naming the tables that can break
it. `storage.by_key(table)` guards rows whose key is the root;
`storage.by_group(groups)` guards rows whose group is the root. A guard's type
carries the root's key type, and `context.build` rejects an invariant without
guards (`Unguarded`), a guard on a table the context does not declare
(`UndeclaredGuard`), or a guarded key or group stored in another format than
the root (`GuardFormat`).

After an accepted or owed decision, the runtime collects the distinct roots
of every edit to a guarded row, whatever workflow made it, so `apart` and
cross-root writes are covered. For each invariant in declaration order and
each root in order, it reads `over` on the turn's post-write state inside
the same transaction, after the reference checks, and stops at the first
failure. A breach is durable like a broken reference: domain edits and
effects are discarded and kept in the trace only as evidence, incoming
work is consumed, and the caller gets `InvariantViolation(name)`. Because
the post-write read is a serializable read, two turns that each pass alone
but together break the rule cannot both commit; one retries and sees the
other.

The observations join the trace under `invariants`, beside the decision's
own reads, so replay answers each from the right snapshot and reproduces a
pass or a breach. Replay reuses those post-write observations only for the
proposal that produced them (see [Replay](#replay)). A turn that edits no
guarded row runs no check, issues no extra statement and keeps its previous
trace. Adding an invariant later changes the rules: replaying an older turn
that edited a guarded row then reports `Diverged`.

An invariant is a backstop, not a replacement for a read. A caller that
needs a typed refusal with detail, such as the headroom left, still reads
the rows in its own load; the invariant catches the workflow that forgot.

### Replay

`runtime.replay` and `replay_delivery` compare the current definition with
a recorded turn. They read no live row, write nothing, queue nothing and
call no receiver.

**A written port's turn** has a trace of version 2: `{"v":2,"revision":N}`,
where N is the definition's `context.revision`, 0 unless set. A port that is
`recorded(state:, facts:)` adds a digest of those two formats, the state and
the facts as loaded, a digest of the state after (null for a refusal) and the
effects. Its decision runs again on the recorded command, time, state and
facts; another reply, evolved state or list of effects is `Diverged`. Only a
recorded turn of the same revision and formats is compared. At another
revision other rules may rightly decide differently, so it is
`InsufficientEvidence`, as is a turn whose port was not recorded and one
recorded before its workflow had a written port. The recorded state makes the
journal grow by its size on every turn. `open` and every transaction compare
the revision with the database ([the release fence](#the-release-fence)).

**A mapped turn** keeps the trace it always had, without a version key, and
the rest of this section is about it. The decision runs again on the recorded
command, time and reads. A read the trace does not hold, another reply, or
another proposal of writes and effects is `Diverged`.

A refused turn's proposal is part of what is compared. A broken reference
or a breached invariant discards the proposal: its answer (or that it was
owed), its writes and its effects, in order. The trace keeps it under
`rejected`, a versioned key after the existing ones, as evidence only:
those writes are never applied and those effects never queued. Without it
a changed decision could match the recorded refusal: under a cap of 10, a
writer changed from proposing 11 to 9 would replay its old breach as
reproduced although the same command is now accepted. The recorded
post-write invariant observations describe the image of the recorded
proposal only, so replay compares the proposal first, and any difference,
11 to 12 included, is `Diverged`. Only for the same proposal do the current
invariants answer from those observations.

Replay checks no foreign key. For a broken reference and the same proposal
it reports the recorded refusal, `ReferenceViolated(table)`; it does not
claim the current schema would refuse it again.

Records written before refused proposals were kept, by 0.1 or by earlier
builds of this release, hold a broken reference or a breach without that
evidence. They replay as `InsufficientEvidence`, never `Reproduced`, as
does evidence in a version this release does not know. Evidence of this
version that does not decode is `Corrupt("journal")`. Their text is
unchanged, and they audit and deduplicate as before. Accepted, owed and
refused turns record no `rejected` key and keep the trace format they
always had. A duplicate submission returns the recorded outcome whatever
replay reports.

The kept proposal copies domain values like the rest of the trace, has the
same access, and `prune_traces` removes it with the trace (see
[Storage and operations](#storage-and-operations)).

## Where errors are caught

| Boundary | Examples | Consequence |
| --- | --- | --- |
| Gleam compiler | A workflow without a port, or with a port of another backend, command, state, facts or change. A definition opened on the other backend. Wrong command, key, value or change type. Writing through a key or a read-only reader. A memory-only operation on a PostgreSQL store. An unfinished address registered as a workflow. An unsealed builder passed to the runtime. A declaration's result used as its table without taking the returned builder. A group, or the wrong kind of table, as a parent or an invariant guard. A codec built other than through `folio/codec`. An outlet receiver that answers with a `Fault` instead of `error.Declined`. Binding a declaration's builder to `_` does compile: a workflow, parent or guard declared on the dropped builder fails at build, and a table declared on it is not in the definition (input validation, below). | The consumer does not compile. [`scripts/rejections`](scripts/rejections) checks 33 invalid clients, each for its diagnostic, and compiles five valid twins. |
| Definition build (`context.build`) | `InvalidName`, `Duplicate`, `ForeignDeclaration` (a workflow whose address was declared on another builder: another context, or a builder value this one was not derived from), `Undefined` (an address declared with no workflow), `InvalidParent` (a parent table declared on another builder), `Empty`, and the invariant checks `Unguarded`, `UndeclaredGuard` and `GuardFormat`. | No definition. |
| Migration (`runtime.migrate`) | A declared table recorded with another shape, other formats at the same revision, a database at a later revision or another engine, or catalog drift: `SchemaChanged`. A DDL error: `Storage(sqlstate)`. | The whole migration rolls back, DDL included. |
| Open (`runtime.open`) | Schema missing, a database at another revision or engine, other formats recorded at this revision, a declared table not recorded or recorded with another shape, catalog drift: `SchemaChanged`. No pool: `Busy`. | No handle. |
| Every transaction of a handle | A release or a newer engine was committed, or the schema dropped: `SchemaChanged`. A release not yet committed: a wait, then the answer or `Busy`. | Nothing recorded; the ID stays unused. |
| Input validation | An empty ID or slot; an ID, encoded key or slot over 512 bytes; NUL characters; a due time outside 0..2^63−1; a codec that does not round-trip: `Invalid`. An address or table not in this definition: `Mismatch`. | Nothing recorded. |
| Written port | See [Written ports](#written-ports): `Port(reason)`, `Constraint(name)`, `Storage(sqlstate)`, `Corrupt("sql row")`. | Folio records nothing and the ID stays unused. The port's own writes roll back too, unless it ended the transaction. |
| Load and plan | A stored value that does not decode to the same text: `Corrupt`. A protected row absent: `MissingRow`. A group above its bound: `ReadLimit`. A cell from another attempt: `StaleWrite`. Two writes to one row: `DuplicateWrite`. A slot used twice: `DuplicateSlot`. An effect to an address not registered in the definition: `Mismatch`. | The attempt aborts; nothing recorded. |
| Decision | The rule returns `Refuse(reason)`. | `Refused(reason)` is durable. |
| Constraint check | A generated foreign key fails. | `ReferenceViolation(table)` is durable; domain edits and effects are discarded; incoming work is consumed. |
| Invariant check | A context invariant fails on the turn's post-write state. | `InvariantViolation(name)` is durable; domain edits and effects are discarded; incoming work is consumed. |
| Concurrent execution | Serialization failure (40001), deadlock (40P01), lock not available or lock timeout (55P03). | The engine retries the attempt, up to five attempts, then returns `Busy`. The retry signal never reaches a caller. |
| Connection, before COMMIT is sent | Any failure on the way to the database, returned or raised: a closed socket, a connection or shutdown SQLSTATE (classes 08 and 57P0) on any statement, BEGIN or ROLLBACK, or an exception from the driver itself (`pog` raises for `pgo` errors it cannot convert, such as `einval` after a restart). | Nothing committed: retried within the same five attempts, then `Busy`. Not counted as contention by admission. No driver exception reaches a caller or counts as a `callback` failure. |
| Admission | Lane full, five-second admission wait exceeded, pool checkout failed, admission manager restarting. | `Busy`. |
| Commit acknowledgement | The connection fails, by an error or a driver exception, while COMMIT is outstanding. | `Uncertain`. |
| Delivery | A ticket from another handle: `Mismatch`. Before its due time: `TooEarly`. Replaced, cancelled or quarantined before it committed: `Obsolete`. An outlet with no connected receiver: `Unbound`. A receiver that did not acknowledge: `Unacknowledged(declined)`, carrying its own answer. A raised exception inside the delivery worker: `CallbackFailed`. | Nothing recorded. A delivery that commits returns `Ok(#(store, Recorded(workflow, outcome)))`, its refusals durable as for `submit`. |
| Replay | The trace was pruned: `TraceExpired`. Kept refused proposal does not decode: `Corrupt("journal")`. A refused mapped turn's record without a kept proposal, or a written port's turn that was not recorded or ran at another revision or in other formats: `Ok(InsufficientEvidence)`. | The receipt still deduplicates. |

Other PostgreSQL errors are `Storage(sqlstate)`, for example `Storage("42501")`
for a missing privilege or `Storage("57014")` when a statement exceeds the
five-second statement timeout or a turn holds its connection that long.
`Internal(reason)` is a failure of the engine's own, such as a statement it
built with parameters PostgreSQL refused or a row it wrote that it cannot read
back; its reason is diagnostic text, not a contract. A panic in application
code during `submit` is not converted to a fault; it reaches the caller and
nothing commits.

What a caller should do with each result of `submit`:

| Result | Action |
| --- | --- |
| `Ok(#(store, Accepted(answer)))` | Return the answer. |
| `Ok(#(store, Owed))` | Report that the obligation was recorded. Model its settlement as domain work. |
| `Ok(#(store, Refused(reason)))`, `Ok(#(store, ReferenceViolation(table)))`, `Ok(#(store, InvariantViolation(name)))` | Return the durable refusal. A new business attempt needs a new ID. |
| `Error(Busy)` | Back off and resubmit the same ID and command. Bound the retries. |
| `Error(Uncertain)` | Resubmit the identical command under the same ID to learn the outcome. |
| `Error(ReusedId)` | Investigate the ID collision. Never change the command on retry. |
| `Error(SchemaChanged)` | Stop using this handle. See [OPERATIONS.md](OPERATIONS.md#on-schemachanged). |
| Any other `Error` | Keep the request unacknowledged and repair the named resource or data. |

`deliver` returns the same outcomes as encoded text, inside
`Ok(#(store, Recorded(workflow, outcome)))`; `codec.decode` with the
address's codecs recovers the typed value. A refusal, a reference
violation and an invariant violation consume the item: it is not
retried. Of its faults, `TooEarly` and `Obsolete` need no action; the
worker's handling of the others is in [Delivery](#delivery).

The type is [`folio/error.Fault`](src/folio/error.gleam). The variants are
frozen at 1.0: a new one is a major-version change. Contention inside an
attempt is an engine signal, not a variant; callers see `Busy` once the
retries are spent.

Identity across deployments is by name. Within one process, a context, table
or address is also a runtime reference: two separately built definitions
with the same names are different values, and using an address from one
with a store of the other is `Mismatch`. Across processes and releases the
schema name and the recorded shapes are the contract.

## A turn in detail

The steps below are PostgreSQL. The memory store runs the same preparation,
validation and receipt code over a dictionary, without steps 1 and 2. A
written port's turn replaces steps 5 to 7 with its own `load`, then `decide`,
`evolve` and `react`, then, unless refused, its own `save`.

1. Check that the address is registered in this definition and the ID is
   valid. Encode the command, verify that it round-trips, and derive the
   instance. Enter the instance's local FIFO lane. The lane is held across
   retries. The rule never receives a pool or a transaction.
2. Enter the lane for this pool and schema, then open a `SERIALIZABLE`
   transaction. One statement sets the lock timeout, the statement timeout
   and the search path, and marks the transaction as the turn's own (the
   setting `folio.turn`). It names no table, so it cannot wait.
3. One statement holds [the release fence](#the-release-fence), reads the
   database clock, which is the turn's `now`, and reads the journal by ID. A
   matching receipt is returned without loading any domain row; a
   mismatching one is `ReusedId`.
4. For new work, claim the instance: insert or increment its revision, and name
   this turn's receipt in `turn`, a foreign key checked at COMMIT. This fences
   a waiter on another VM whose snapshot predates the previous turn. For a
   delivery, an item due after `now` is `TooEarly`; otherwise delete the exact
   pending item in the same transaction; if it is gone, replaced or
   quarantined, the delivery is `Obsolete`.
5. Run the loader's reads and record each observation. Project them into
   plain state and facts. Run `decide`, then `evolve` and `react`. They are
   plain functions, so a unit test calls them directly.
6. Check each proposed write against this attempt, encode it, and validate
   effect targets, slots and due times. Sort distinct edits by table, group
   and key, so concurrent turns lock rows in the same order.
7. Apply the edits. Records tables update only the columns that changed and
   insert only when no row exists. If the context declares any reference,
   the edits run inside a savepoint and each generated foreign key is checked
   in table-name order. A failure rolls back to the savepoint and records
   `ReferenceViolation(table)` with no effects, keeping the proposal in the
   trace. Other constraint failures
   are faults. Then each invariant guarding an edited row reads the
   post-write state; a breach rolls back to the same savepoint and records
   `InvariantViolation(name)`, keeping the proposal and the observations.
8. Insert the receipt and trace, but only if the transaction is still marked
   as the turn's own. It is Folio's first write after a port, and every later
   one follows it. Queue work, replace the work in each armed
   slot, and delete each disarmed slot. Commit. A duplicate racing on another
   instance cannot commit a second receipt for the same ID: the insert finds
   the row, the attempt retries and step 3 returns the receipt.
9. Leave both lanes. Only committed work can be fetched.

## Two meanings of freshness

If the last two people each try to leave a shift, both can read two people
and write different rows. Checking only the written rows misses the
violation. A serializable transaction observes the roster predicate. If both
committed there would be no valid serial order, so one must retry. The same
reasoning covers two bookings that observe an empty group and insert
different guests. PostgreSQL tracks these dependencies and may also abort on
coarser access patterns, especially on small tables. See
[transaction isolation](https://www.postgresql.org/docs/17/transaction-iso.html).
`examples/src/faults.gleam` forces both races with barriers.

A booking that reads an open door can serialize before a concurrent closure
even if the closure commits first. For a rule that requires an existing row
to stay unchanged by others until commit, `data.protect` reads it
[FOR SHARE](https://www.postgresql.org/docs/17/explicit-locking.html#LOCKING-ROWS).
An absent row yields `MissingRow`. To pin a range physically, introduce a
guard row that every competing writer updates. Ordinary serializable absence
checks need no such row.

## Contention and progress

Admission is local to a VM and runs before a connection is checked out
([`folio_admission.erl`](src/folio_admission.erl)). Each instance has a
lane that admits one turn at a time. Each pool and schema has a lane that
starts at eight concurrent attempts, halves on a serialization conflict to a
floor of one, and adds one after twelve clean attempts up to sixteen. A lane
is discarded when it empties, so the next burst starts at eight again. Each
lane holds at most 256 callers, holders included, and a caller waits at most
five seconds to enter. A caller that dies releases its place. These are
throughput heuristics. Correctness across VMs rests on the database.

The admission manager is a `gen_server` under `folio_sup`, the supervisor of
the `folio` OTP application ([`folio_app.erl`](src/folio_app.erl)). It
exists before the first transaction. While its supervisor restarts it,
callers get `Busy`, never a wrong outcome.

A transaction sets a 750 ms lock timeout and a five-second statement
timeout. A conflict allows five attempts in total, with random sleeps of
under 20 ms between them, and recomputes the decision on new reads each
time, as [PostgreSQL recommends](https://www.postgresql.org/docs/17/mvcc-serialization-failure-handling.html).
The driver closes a connection that one attempt has held for five seconds, and
the turn then ends with `Storage("57014")`. There is no other end-to-end
deadline. Guards, other locks, database failures and
overload can delay or reject a turn. Back off on `Busy`.

## Storage and operations

Folio creates and checks every table in the context's schema
([`internal/sql.gleam`](src/folio/internal/sql.gleam)). Key columns are
`text COLLATE "C"`. All columns are `NOT NULL`, except the slot of a pending
item and the turn of an instance. The application creates the tables of its
written ports itself, in this schema or another; Folio does not check them,
except that this schema holds no function or operator and no table under a
name the definition declares.

| Table | Contents |
| --- | --- |
| Keyed table (`storage.table`, `storage.groups`, `storage.references`) | `bucket`, `item`, `value`, all text; primary key `(bucket, item)`. A standalone table uses an empty bucket. |
| Records table (`storage.records`) | The named key column and one typed column per field: `text`, `bigint` or `boolean`. |
| Child table (`storage.children`) | The group column, the key column and the fields; primary key `(group, key)`; the group column references the parent's key. |
| `folio_formats` | One row per workflow or outlet: its key kind and codec formats, and the revision they belong to. |
| `folio_versions` | Only in a context that `runtime.migrate` installed: the append-only history of its tables' shapes, and four engine rows that make an older Folio refuse. |
| `folio_instances` | One row per instance that has run a new turn: its revision, and `turn`, the receipt of its latest turn. It is null for an instance last claimed before the column existed. |
| `folio_journal` | One receipt per message ID or work item ID: owner, destination, command, time, result, detail, the JSON trace (see [Replay](#replay)), and `recorded_at`. |
| `folio_pending` | Queued commands and deadlines: due time, destination, command, optional slot, and the delivery worker's `available`, `failures`, `paused` and `reason`. |

Two views hold no data; their names are the fence: `folio_engine_4`, and
`folio_revision_<n>` for the release the database is at.

`folio_turn_recorded` is the foreign key from `folio_instances.turn` to
`folio_journal`, `DEFERRABLE INITIALLY DEFERRED`. Generated foreign keys are
named `folio_fk_<table>` and are deferred the same way, so a turn can write a
child before its parent. A keyed `references` table links its value to the
parent's key and gets an index on it.

The read language is closed: `data.get` (a point), `data.protect` (a point
held `FOR SHARE`), `data.all` (a whole group, or a whole table), `data.cells`
(the same read, returning cells for every key of the group), `data.count`
(a group's size, recording only the number) and `data.at_most` (a count,
then the group if it is within the bound). Both stores implement each
operation, and the journal records each observation.

A corrupt value affects only the loads that read it. A whole-group read
depends on every row in the group. The delivery worker quarantines an item
that keeps failing and moves on; see [Delivery](#delivery).

Traces copy domain values, including sensitive ones. `runtime.prune_traces`
removes traces older than a given age and keeps the rest of the receipt, so
deduplication still works and replay returns `TraceExpired`. There is no
API to delete receipts, instance rows or domain rows for erasure. See
[OPERATIONS.md](OPERATIONS.md#retention-and-erasure).

## Migration and deployment

A context with written ports is installed and changed by its own migration
files (`STORAGE.md`, sections 2.4 and 9). `runtime.migrate(definition, pool)`
is for a context with mapped tables, and goes when the mappings go. It is a
deployment step run by the schema owner. In one `READ COMMITTED` transaction
with a five-second lock timeout it:

1. takes a transaction-scoped advisory lock keyed by the schema name, so
   concurrent migrations of one schema run one after another;
2. creates the schema and the engine tables if absent;
3. reads `folio_versions` and refuses with `SchemaChanged` if a table the
   definition declares is recorded with another shape, or if an engine
   resource is unknown to this library;
4. applies engine upgrades, creates the formats table and the two views where
   they are missing, and renames the view of an earlier revision to the
   definition's own; a database at a later revision is refused;
5. creates new tables and their foreign keys, and appends one row per new
   resource;
6. checks the live catalog, and each workflow's formats as `open` does.

Any failure rolls back the whole transaction, DDL included.
`examples/src/migrations.gleam` runs twelve concurrent migrations of one
release, older and newer releases migrating together, a release whose DDL
fails part way, and a move to a later revision.

Resources are the engine parts (`engine`, `engine:delivery`,
`engine:retention`, `engine:turn`) and each table (`table:<name>`, shaped by
its codec formats or columns and its parent). Migrations only append. Removing
a table from a definition leaves it installed and recorded. Changing a table's
shape is refused; use a new name.

`runtime.open(definition, pool)` runs no DDL. It holds the release fence,
checks the live catalog and that every declared table is recorded with the
same shape, and compares each workflow's formats with its row in
`folio_formats`. A row of the same revision must match. A missing row, or one
of another revision, is written anew, so the application role needs `INSERT`
and `UPDATE` there. `open` does not read pending work:
`runtime.unreadable(definition, pool)` lists the items a definition cannot
take, at any revision and without an open store.
`examples/src/formats.gleam` changes a command, an answer, a refusal and a key
format, each on its own. The catalog check refuses:

- a missing table or column, or a column with another type, nullability,
  collation, default, identity or generation;
- an unlogged table or one with row-level security enabled;
- primary keys, unique constraints, exclusion constraints and foreign keys
  that differ from the generated ones, including the deferral, actions and
  match type of a foreign key;
- a missing or unusable required index, or an extra unique index;
- any function or operator in the schema, since one could take precedence
  over `pg_catalog` in Folio's SQL.

Extra non-unique indexes are accepted. Triggers, check constraints and
grants are not checked. `examples/src/catalog_checks.gleam` covers each
refusal.

A definition serves any installation at its revision and engine whose
recorded tables include its own with the same shapes. So, within one revision:

- a handle opened before an additive migration keeps serving every contract
  it declares;
- an older release can be rolled back to without a schema rollback, and
  migrating an older definition changes nothing;
- `ready` and the delivery worker return only work addressed to workflows
  the handle declares. Work for a workflow that only a newer release knows
  waits, visible in `backlog`, until a handle that declares it runs.

`examples/src/deployment.gleam` runs this under a restricted application role.

### The release fence

A release that old code must not write beside raises `context.revision` and
renames `folio_revision_<n>` in the transaction that changes the tables. A
newer engine renames `folio_engine_4` in the same way. After the prelude, the
first statement of every transaction of a handle selects from both views by
the names the handle was built for. Three properties of PostgreSQL do the work:

- Names are looked up in the current catalog. A missing one is
  `SchemaChanged`, before anything is loaded or taken.
- Reading a view locks its name until the transaction ends. A rename waits
  for transactions in flight, and a transaction waits for a rename that is
  not committed. The lock timeout is already set, so that wait is contention:
  another attempt, then `Busy`, which a worker does not count as a failure.
- The prelude took the snapshot, which can be older than a release committed
  since. The statement also reads the name from `pg_class` as data, which
  follows the snapshot. If the snapshot does not hold it, the transaction
  would read the previous release's rows, so it runs again.

A turn, `audit`, `replay` and an outlet's look for an earlier receipt read the
receipt in that same statement. `ready`, `now` and an outlet's check that an
item is due take its clock. `upcoming`, `inspect`, `backlog`, `quarantined`,
`resume`, `prune_traces`, `open`, the worker's page and its count of a failure
run it before their own statement. `unreadable` is asked across revisions, so
it reads only the engine's name.

`examples/src/upgrade_safety.gleam` and `release_fence.gleam` run releases up
and down against open handles, workers, prefetched tickets and turns in
flight. They include a release that rolls back, one that stalls, and one that
commits between a turn's snapshot and its fence. Releases built before the
fence, such as the 0.1 baseline, do not read it; stop them first.

Code of one revision runs side by side during a deployment. A behaviour
change under an unchanged revision and unchanged formats is not detected.
Keep rules compatible across the releases that overlap, or raise the revision,
and keep old decoders while queued work and retained receipts use them (see
`codec.initial` and `codec.upgrade`).

## Delivery

Effects become rows in `folio_pending` when their turn commits.

- `workflow.send(to, command)` queues work due at the sending turn's `now`,
  so it is due as soon as the turn commits.
- `workflow.arm(slot, due, to, command)` queues work due at `due` in a named
  slot of the arming instance, replacing what was there.
- `workflow.disarm(slot)` deletes the work in that slot of the same
  instance. A slot belongs to the instance that armed it; disarming it from
  another instance does nothing.
- `workflow.publish(outlet, command)` queues work for an outlet.

A work item ID is derived from the parent message ID and the effect's
position, so running the same message again produces the same IDs.

Inside a context, the receiving turn deletes the pending item in its own
transaction. Each item therefore commits at most one turn, and a repeated
delivery of a committed item returns its receipt. Delivery is retried until
it commits, the item is quarantined, or a later turn replaces or cancels it.
There is no ordering guarantee between items; the worker reads them by due
time and ID.

A delivery's turn is recorded like a submission's, under the work item ID,
and a refusal is as durable there as anywhere. `runtime.deliver` returns
the store with `runtime.Recorded(workflow, outcome)`, the type `audit`,
`audit_delivery` and the simulator also use. The outcome is a
`runtime.Outcome(String, String)`: a ticket does not carry the destination's
answer and refusal types, so they are its encoded text (`Accepted(text)`,
`Owed`, `Refused(text)`, `ReferenceViolation(table)`,
`InvariantViolation(name)`; an outlet item is `Accepted("")`). A redelivery
returns the outcome recorded first. `runtime.audit_delivery(store, id)`
finds the turn by the work item ID, which outlives the ticket and its store
handle and appears in worker events and quarantine listings; `audit` finds
only submissions. Both audits carry the recorded outcome. The worker's
`Processed` event and the simulator's `Delivered` frame carry the outcome
too.

The delivery worker ([`runtime.gleam`](src/folio/runtime.gleam),
[`folio_poller.erl`](src/folio_poller.erl)) selects items with database
time in Unix milliseconds, in pages of 16, and returns to the oldest due
item after 64 deliveries so that retried and late items are reached under a
growing backlog. It delivers a page in concurrent lanes, one per workflow
instance, or one per item whose instance cannot be computed because its
decoder or key function raises. Within a page an instance sees its items
one at a time in due order, and a lane stops at its first fault of any
kind, and the items after it wait for a later page. A postponed or failed
item can be overtaken on a later page by a later item of the same
instance. A lane never holds back another lane.

The page runs in a process of its own and is joined lane by lane before
the next poll, so no turn or receiver call of one page overlaps the next
page, and an answer can only be read by the lane that asked for it. A lane
or page that dies without answering is reported as
`Unavailable(Internal("delivery page"))`; its unfinished items stay pending
and the worker polls again after a second. On stop the worker starts no new
poll and no new item, waits up to 8 s for the page in flight (within the
supervisor's 10 s shutdown) and then kills it; whatever had not committed
stays pending. A receiver call is bounded at 5 s: a call still running then
is killed, the delivery is `Uncertain` and postponed, and a late answer is
discarded, so the next call uses the same stable ID.

The observer runs in one process per worker, one event at a time, fed
through a queue of at most 256 events; it never runs on a lane. Further
events are dropped and counted, and the observer receives `Dropped(n)`
before its next event. Several workers on one or many VMs may run against
one schema; a lost race is `Obsolete` and skipped. Every delay below is
counted from the failure, in database time, so a slow receiver is not
called again as soon as it returns. Faults are handled by kind:

| Fault | Worker behaviour |
| --- | --- |
| `Busy`, `Uncertain`, or `Storage` of class 53 (class 08, 57P, 40 and `55P03` are also postponed, but the transaction boundary already turns them into `Busy` or `Uncertain`) | Postponed by a quarter of its lateness, between 100 ms and 10 s; not counted. |
| `Unacknowledged(RetryLater(_))`: the receiver asked to be called later | Postponed the same way; not counted. |
| `Unacknowledged(Rejected(reason))`: the receiver rejected the item | Counted with reason `rejected <reason>`, at most 200 characters of it. |
| Any other `Storage(sqlstate)`, such as a missing privilege or a statement timeout, or `Internal(reason)` | Counted with reason `storage <sqlstate>` or `storage <reason>`. |
| `Port(reason)` | Counted with reason `port <reason>`, at most 200 characters of it. |
| `Obsolete` | Skipped. |
| `SchemaChanged`, or a failed poll | `Unavailable` event; the worker backs off from `poll_ms`, doubling, to at most 30 s (or `poll_ms` if larger). |
| Anything else | Counted. The item becomes available again 100 ms, then 200 ms, after the failure; the third counted failure pauses it with a reason: `corrupt`, `callback` (an exception in a decoder, key function, rule or receiver), `guard` (a `MissingRow`), `contract` or `invalid`. Two workers that fail the same fetched item count it once. |

A paused item is quarantined. It stays in `folio_pending` until
`runtime.resume(store, id)` clears it, which resets its failures.

An outlet declares a typed destination outside the context
(`workflow.outlet`, which registers it and the turn that forwards to it).
`runtime.connect(store, outlet, receiver)` binds a receiver on a PostgreSQL
handle; `runtime.start` and `runtime.supervised` refuse to start until every
outlet is connected. Delivering an outlet item:

1. checks, in its own transaction, that the item is still pending and due;
2. calls `receiver(id, command, now)` outside any transaction, with the
   stable ID `folio:<schema>:<work item ID>` and the database time of
   step 1, and waits at most 5 s for it (beyond that, `Uncertain`);
3. on `Ok(Nil)`, runs the local turn that consumes the item and records it.

A receiver answers with its own closed type, `Result(Nil, error.Declined)`,
never with a `Fault`: `RetryLater(reason)` or `Rejected(reason)`. A delivery
returns either as `Unacknowledged(declined)`, which only a receiver's answer
produces, so nothing a receiver says, including a fault it got from another
context, is read as the source context's own `Obsolete` or
`SchemaChanged`. A receiver that forwards to another context maps that
context's fault to one of the two itself.

A failure or crash between 2 and 3 calls the receiver again with the same
ID, and two workers can call it at the same time, because step 1 is not a
lease. Delivery to an outlet is at least once; the receiver must deduplicate
by the ID and return `Ok` only after it has durably accepted the command.
`examples/src/handoff.gleam` loses an acknowledgement and recovers without a
second credit. Outlets cannot be connected to a memory store; their
deliveries there fail with `Unbound`.

## Time

The store owns time; no caller passes it. Time is a nonnegative 64-bit
integer.

- **PostgreSQL** stamps each turn with the database clock in Unix
  milliseconds (`clock_timestamp()`), read by the statement that holds the
  release fence, so it costs no extra round trip. That time is the decision's `now`, the receipt's time, the base
  for every `send` and for due times a rule computes from `now`, and the
  bound for which work is due: `ready` and the worker select items
  due by it, and taking an item that is not yet due is `TooEarly` inside
  the turn's own transaction. Turns on one instance serialize on the
  instance row, and a turn that waits behind another retries with a fresh
  clock reading, so sequential turns on one instance record times that do
  not decrease while the server clock does not step back (see
  [OPERATIONS.md](OPERATIONS.md#time)). `runtime.now(store)` reads the same
  clock.
- **Memory** keeps an explicit clock that starts at 0, in whatever unit the
  application chooses. `runtime.at(store, now)` moves it; an earlier time,
  or one outside 0..2^63−1, is `Invalid("time")`, so time in a memory store
  never runs backwards. Turns, `ready` and delivery use the clock;
  delivering a ticket whose due time is after the clock is `TooEarly`.
  Snapshots are values, so a test can branch from an older store, but no
  store's own clock moves back. The simulator sets the clock to each
  frame's time, starting at the store's clock.

Before this, callers passed `now` to every call, and two callers with
different clocks could make time run backwards on one instance: a rule
such as "free the hold once it expired" then judged one turn against a
later time than the next and could oversubscribe.

## What Gleam's types cannot check

The compiler rejects a port of the wrong backend or types, wrong command, key,
value and change types, writes through a reader, and mixing memory-only and
PostgreSQL-only operations. The rest is checked when the definition is built,
when the store opens, or on each turn:

- **Purity and determinism.** Gleam has no effect types. Folio cannot detect
  I/O in a callback; it reruns callbacks on retry and replay.
- **What a port does with its connection.** See
  [Written ports](#written-ports).
- **Linear use of cells.** A cell could outlive its attempt. Each write is
  checked against the attempt that read it (`StaleWrite`, `DuplicateWrite`).
- **Codec totality.** A codec is opaque, but `codec.custom` still takes a
  pair of functions. Every encoded value is decoded and compared before use
  (`Invalid`), and every stored value must re-encode to the same text
  (`Corrupt`).
- **Membership.** Declaring a table or address registers it on the builder
  the declaration returns, and `build` refuses an address with no workflow
  (`Undefined`) and a workflow over another builder's address
  (`ForeignDeclaration`). Tables and addresses are still values that any
  code can hold: a table or address of another definition, including one
  declared on a builder value that was then dropped and only read, fails at
  use (`Mismatch`). An effect whose target is another definition's address
  builds and fails on every turn that produces it.
- **Names.** Context, table, column and workflow names are strings checked at
  build: a lowercase letter, then lowercase letters, digits or `_`, at most
  40 bytes, not starting with `pg_` or `folio_`, not `public` or
  `information_schema`. Column names also exclude PostgreSQL system column
  names.
- **The database.** The live schema is outside the program; `migrate` and
  `open` check it.
- **Connected outlets.** Receivers are bound at runtime; start refuses an
  unconnected outlet.
- **Module boundaries.** The engine lives in `folio/internal/*` modules, and
  no public module has an `@internal` function. Gleam does not stop another
  package from importing an internal module; those modules are not part of
  the contract.

## Known limitations

- The read language has points, whole groups and counts. There are no
  filters, aggregates or joins ([PROPOSALS.md](PROPOSALS.md) P2). A group
  grows without bound; `at_most` turns growth into a permanent `ReadLimit`.
- Columns are non-null `text`, `bigint` and `boolean`, and `columns.enum` as
  text. Keys are text. There are no numeric, time or nullable columns, no
  grandchild tables, no adoption of existing tables and no change to an
  installed table's shape.
- A cross-row rule holds only if every writer reads its rows.
- Deadline slots belong to the instance that armed them
  ([PROPOSALS.md](PROPOSALS.md) P4). Deadline targets are ordinary addresses
  that any caller can submit to.
- A delivery's outcome is encoded text; decoding it with the
  destination's codecs is left to the caller.
- `codec.upgrade` expresses one revision after `codec.initial`. How to add a
  third revision is not settled.
- There are no transactions across contexts or schemas. Outlets are at least
  once.
- `folio_journal` and `folio_instances` grow without bound. Only traces can
  be pruned.
- Turn time on PostgreSQL is the database server's clock. Callers cannot move
  it, but a server clock step or a failover to a host with another clock
  can; there is no per-instance monotonic check
  ([OPERATIONS.md](OPERATIONS.md#time)).
- One delivery worker delivers one item at a time. Run more workers for more
  throughput; [RESULTS.md](RESULTS.md) has one-machine numbers.
- Delivery events carry no attempt counts ([PROPOSALS.md](PROPOSALS.md) P5),
  and there is no telemetry integration beyond the observer callback.

## Choosing this design

The closed read language makes every read executable on both stores and
replayable from the journal. Adding an operation requires its memory
semantics, SQL translation, trace representation and conformance tests. This
costs expressiveness. A domain that needs native money columns, joins during
a turn, partial indexes or rich checks should weigh that first.

To compare designs, run the same client workloads on each candidate. Check
which mistakes compile, how many rules are duplicated across stores, how a
new invariant is added, what survives a lost reply, how a recorded decision
is explained, and how much unrelated work slows down on the same hardware.
