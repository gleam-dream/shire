# Folio design and safety boundary

## What a machine owns

One machine owns the meaning of an address, the command accepted there, the outcome type and any deadline slots. A context owns the relations and the library owns the transaction. Two machines can write the same row because the transaction covers every read and write that informs the decision. Each machine must still preserve the domain invariant when run by itself, unless the context declares it.

## Context invariants

A rooted context can declare a rule over shared rows once, with `context.invariant`: a name, a read of one root (`over`), a pure check (`holds`) and the guards that name the rows able to break it. `storage.by_key(table)` guards rows whose key is the root; `storage.by_group(groups)` guards rows whose group is the root. A guard's type carries the root's key type, and the build rejects an invariant without guards, a guard on a table the context does not declare, or a guarded key or group stored in another format than the root.

After an accepted or owed decision, the runtime collects the distinct roots of every edit to a guarded row, whatever the workflow, so `apart` and cross-root writes are covered. For each invariant, in declaration order, and each root, in order, it runs `over` on the turn's post-write state inside the same transaction, after the reference checks, and stops at the first failure. A breach is a durable outcome like a broken reference. Its observations join the trace under `invariants`, beside the decision's own reads, so replay answers each from the right snapshot and reproduces a pass or a breach. A turn that edits no guarded row runs no check, issues no extra statement and keeps its previous trace. A table left out of the guards is not checked; that mistake now lives in one declaration.

In a rooted context, `at` derives a root and `under` derives a root and a second component. `apart` works with or without a root. The instance identity includes the machine name and the canonical encoded key. An under machine takes only its own instance in the database. It can explicitly protect a root fact. There is no implicit lock hierarchy or tenant access control.

Keep table handles private to a context module. Export typed operations, such as a balance lookup or a load of two transfer legs. A module that only receives `data.reader` sees plain values. Giving a module a table gives it the power to load any point in that table. A dynamic loader can choose its next read from the result of a previous one.

## Where errors are caught

| Boundary | Examples | Consequence |
| --- | --- | --- |
| Gleam compiler | Wrong command, key shape, value or change type. Trying to mutate through a key or read-only projection. Passing a live store to the simulator. | The consumer fails to compile. See scripts/rejections. |
| Program build | Duplicate names, reserved names, foreign declarations, missing or grouped FK parent, empty machine set, an invariant without guards or guarding an undeclared table or a key in another format than the root. | No program. |
| Store open | A declared table or endpoint missing or recorded with another shape, a changed reference target, catalog drift, or an engine generation this library does not know. Resources a newer definition added are allowed. | No new handle. |
| Load or plan validation | Wrong context or undeclared handle captured in a closure, stale cell, two writes to one row, repeated deadline slot, malformed value, missing protected row. | The attempt aborts without a receipt. |
| Decision | A domain rule returns a typed refusal. | Only the refusal, observations, instance revision and any incoming acknowledgement commit. |
| Constraint check | Generated foreign key fails. | Discard all domain edits and effects, record the affected table and consume incoming work. |
| Invariant check | A context invariant fails on the turn's post-write state. | Discard all domain edits and effects, record the invariant's name with its observations and consume incoming work. Return `InvariantViolation(name)`. |
| Concurrent execution | A serialization conflict, deadlock or lock timeout. | Retry the entire attempt within budget. On exhaustion return Busy. |
| Commit acknowledgement | Connection lost after the successful callback. | Uncertain. Resubmit the same ID and envelope. |

A context identity is a fresh runtime reference. Two handles created separately with identical names are distinct within the process. The schema name and declared formats are the cross-deployment contract. Only a matching ID, destination, canonical payload and instance may reuse a receipt.

Gleam cannot prove purity, linear use, total codecs, complete business rules or adherence to an external protocol. An application can still import an unrelated SQL client or close over stale data. Do not put I/O, wall-clock reads, random numbers or hidden caches in any callback. Use command fields, a fresh transactional read or the supplied logical time. Restrict database privileges and keep external writers out of the schema. This API is a correctness boundary for cooperative code.

## A turn in detail

1. Validate the endpoint, encode the message, derive its owner and enter a local FIFO for that owner before checking out a connection. The machine never receives a pool or transaction.
2. Open a serializable attempt. Read the journal first. An existing receipt bypasses domain loading, including rows that have since become unreadable.
3. For new work, insert or update the instance revision. This fences waiters with an old snapshot on other VMs. Consume a matching incoming ticket in the same transaction. A superseded ticket aborts here.
4. Interpret only the requested point and group reads. Record the actual observations, including missing points and empty groups. Project into plain facts and state. Run the same evaluation function used outside the database.
5. Check each proposed cell against the attempt stamp. Validate effect targets, slots, due times and codecs. Sort distinct edits by table, group and item so transfers acquire their row locks in the same order.
6. Apply edits. Generated foreign keys check the final image, allowing children before parents. PostgreSQL uses a savepoint around domain edits and checks links in table-name order. Memory checks the proposed image in that same order. Unknown constraint failures remain faults. Then the invariants of every root the edits touched read the post-write image; a failure rolls back to the savepoint. A predicate an invariant reads is protected like any other serializable read, so two turns that each pass alone but together break a rule cannot both commit.
7. Insert the receipt and trace under the context-wide message ID. Enqueue typed commands and replace or cancel deadline slots. Any commit failure rolls back the complete transaction, including the ticket consumption. A duplicate racing across different instances cannot commit a second receipt.
8. Release admission. Only committed effects can be fetched. A child ID is derived from the parent ID and effect position in a separate namespace. Consumers may retry without deciding an already committed request again.

The memory reference interpreter runs the same relational preparation, validation, outcome and trace code. Native memory projections share the decision and receipt loop and retain model snapshots locally for replay. See [persistence mappings](MAPPINGS.md). It models serial histories. Concurrent branches from the same snapshot must never be merged. One scheduler owns the current snapshot.

## Two meanings of freshness

If the last two people each try to leave a shift, both can read two people and write different rows. Checking only the written rows misses the violation. A serializable transaction observes the roster predicate. If both committed there would be no valid serial order, so one must retry. The same reasoning covers two bookings that observe an empty group and insert different guests. PostgreSQL tracks these dependencies and may also abort on coarser access patterns, especially on small tables. See [transaction isolation](https://www.postgresql.org/docs/17/transaction-iso.html).

A booking that reads an open door can sometimes serialize before a concurrent closure even if the closure commits first. For a rule requiring an existing row to stay unchanged by others through commit, `protect` requests [FOR SHARE](https://www.postgresql.org/docs/17/explicit-locking.html#LOCKING-ROWS). An absent row yields MissingGuard. To pin a range physically, introduce a persistent guard row and ensure every competing writer updates it. Ordinary serializable absence checks need no such row.

## Contention and progress

The per-instance queue holds one caller across retries. A second, per-pool and schema queue admits database attempts. It starts at eight, halves on a conflict to a floor of one, and probes one additional slot after twelve successes up to sixteen. It resets on idle. These are local throughput heuristics. Correctness across processes and hosts rests on database isolation, the instance row and the journal key.

Each lane allows 256 callers including holders and waits up to five seconds for admission. Callers are monitored. A killed holder releases its place. A transaction sets a 750 ms lock timeout and a five-second statement timeout. A conflict allows up to five total attempts with jitter between them. The entire decision is recomputed on new observations, following [PostgreSQL retry guidance](https://www.postgresql.org/docs/17/mvcc-serialization-failure-handling.html). These limits do not set an end-to-end deadline. Guards, other locks, database failures and overload can still delay or reject a turn. Back off on Busy.

## Storage and operations

- Named records use declared column names and SQL types. Child groups reference their parent through the group key. Only fields that differ from the observed values are updated.
- Each legacy key/value relation has `bucket`, `item` and `value` text columns with C collation. The primary key is the first two columns. A standalone table uses an empty bucket. A reference links a child's bucket and value to a standalone parent's bucket and item. A unique claim uses a keyed table, observes its absence and refuses a different owner. An unconditional put can replace an existing owner. Keep the claim operation private.
- `runtime.migrate` takes a transaction-scoped migration lock per schema and appends to one history in `folio_versions`; concurrent migrations serialize, and an interrupted one rolls back with its DDL. `runtime.open` needs no DDL privilege. It checks the live catalog of every declared table and that each declared resource is recorded with the same shape.
- A definition serves any installation whose declared resources include its own. Migrations only append, so a handle opened before an additive migration stays correct for every contract it declares, an older release can be rolled back to without a schema rollback, and migrating an older definition changes nothing. Polling and `ready` return only work addressed to declared workflows: work for a workflow only a newer release knows waits, visible in `backlog`, until a handle that declares it runs.
- Only the engine is fenced. Every transaction reads the engine generation in the same round trip that sets its limits and scope. Once a newer library installs a newer engine, a handle built for the older one refuses every transaction with SchemaChanged and its poller reports unavailability; nothing it refused is recorded, so the message ID stays unused. Libraries older than this fence cannot acquire it.
- Mixed-version deployments still run old and new code side by side. A behaviour change under an unchanged contract is not detected; rules must stay compatible across the releases that overlap. Keep old decoders available until pending work and retained receipts have been dealt with. The application role needs only SELECT on `folio_versions`; only the schema owner may change it.
- `folio_instances` stores revision fences. `folio_pending` stores commands and deadlines. `folio_journal` stores inputs, outcomes and JSON traces of reads, edits and pending work. Replay compares the complete plan against recorded facts, without reading the present domain rows. A constraint decision reports the recorded violation separately. An invariant breach replays from its recorded observations. A trace is per request and carries no global commit ordering.
- A corrupt point affects loads that touch that point. An entire group read depends on all its rows. Page through failed deliveries to avoid repeatedly stopping at the first poisoned item. Repair the data and rescan.
- Traces duplicate domain data, including sensitive values. Plan access, retention and erasure for all these tables. Deleting receipts shortens the deduplication window. There is no automatic erasure policy, compaction, publisher, external service runner or transaction across stores.

## Choosing this design

The closed read language makes point and group queries executable on both backends. Adding a new operation requires defining its memory semantics, SQL translation, replay representation and conformance tests. This costs expressiveness. A domain needing native money columns, arbitrary joins during a turn, partial indexes or rich checks should evaluate that limitation first. Typed column projections use the existing cell and observation contract.

At comparison time, run the same independent client workloads on each candidate. Check which mistakes compile, how many rules are duplicated across stores, how a new invariant is added, what survives a lost reply, how a recorded decision can be explained, and how much unrelated work slows down on the same hardware.
