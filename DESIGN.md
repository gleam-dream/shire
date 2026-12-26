# Architecture and guarantees

[Start here](README.md) · [Tutorial](TUTORIAL.md) · [API](SURFACE.md) · [Storage](STORAGE.md) · [Operations](OPERATIONS.md)

Shire runs workflows that outlive a process. A **context** is the unit of
data ownership. A **workflow** is the unit of behavior. A **turn** is the
unit of atomicity. A process can stop between turns because the next command,
deadline or outstanding obligation is already in PostgreSQL.

## One context, many workflows

The [case desk](pilot/README.md#model) has two workflows over one table.
A clerk resolves a case. A deadline can also escalate it. Each workflow loads
the current case through its own port. Neither needs to own the other workflow
or keep a second copy of the case.

```mermaid
flowchart TB
  client["Caller · ID and command"] --> submit
  subgraph context["Case desk context"]
    submit["Runtime · select workflow and instance"]
    submit --> manage["Manage a case"]
    submit --> escalate["Escalate a case"]
    manage --> portA["Management port"]
    escalate --> portB["Escalation port"]
    subgraph schema["One PostgreSQL schema"]
      cases[("Application rows · cases")]
      journal[("Shire · receipts and instance claims")]
      pending[("Shire · pending work and deadlines")]
    end
    portA --> cases
    portB --> cases
    submit --> journal
    submit --> pending
    pending --> worker["Worker · deliver committed work"]
    worker --> submit
  end
```

The arrows show dependencies. A turn uses **one** workflow and its port.
Shire wraps the port's reads and writes, receipt and queued work in the
same transaction. The worker runs separately. A deadline can cause another
turn long after the original caller has gone.

| Question | Where the decision belongs |
| --- | --- |
| Must two changes succeed or fail together? | One command, one transition and one port that saves all affected rows. |
| Can two commands independently change the same rows? | Separate workflows can share tables. Each must preserve the invariant on its own. Use [constraints or a shared rule](STORAGE.md#a-rule-that-every-writer-must-keep). |
| Can a later turn do the work? | Queue a typed message or deadline. The recipient loads its own facts at delivery time. |
| Does another context own the decision? | Use an [outlet or event](#delivery). Each context commits separately. Design for a refusal, delay or repeated delivery. |

## From declaration to delivery

1. **Build.** Declare addresses on a context builder. Bind each to a port
   and three functions. `context.build` checks the declarations and returns
   a definition. Keep the addresses from that definition.
2. **Open.** A PostgreSQL store pairs the definition with an application-owned
   pool. A memory store pairs it with a native Gleam value. A port is a
   mapping between records and the state and facts a command needs.
3. **Submit.** The caller supplies an address, command and stable message ID.
   The runtime computes the instance key. A matching receipt answers a retry
   without running the decision again.
4. **Decide.** For new work, `load` reads the relevant facts. `decide`
   chooses an outcome. For a change, `evolve` computes the next state and
   `react` describes effects. `save` applies the change. A conflict can
   repeat this attempt with fresh facts and a new database timestamp.
5. **Commit.** The caller can now recover the recorded outcome. Workers
   deliver committed effects. A later reply is another command. Neither
   a pending deadline nor an owed answer holds a transaction open.

### An instance key and a message ID do different jobs

| Identity | Example | Scope |
| --- | --- | --- |
| Root | Company 17 | Optional part shared by related keys |
| `at` | Company 17 | One instance of this workflow per root |
| `under` | Company 17, December | One instance per root and part |
| `apart` | Calendar day | An independent identity, also available in a rootless context |
| Message ID | Request 831 | Identifies a single submission within the context, across retries |
| Deployment ID | The identity stored in `shire_deployment` | Distinguishes outgoing work from different databases of the same context |

## Where safety comes from

| Boundary | What Shire checks | What the application must do |
| --- | --- | --- |
| Gleam types | Address payloads, key types, deadline ownership types and store modes | Give different kinds of ID distinct types. Keep callbacks pure. |
| Build and open | Declaration consistency, expected runtime schema, release revision and recorded formats | Maintain migrations, compatible rules and the application's constraints. Some effect targets are checked only when emitted. |
| One attempt | Instance claim, serializable reads, receipt identity and atomic writes | Load every relevant predicate through the supplied handle. Keep SQL in the correct phase. |
| After commit | Durable work and repeat detection while identifying records remain | Deduplicate external calls. Protect the [identity and history needed for recovery](OPERATIONS.md#recovery-checklist). |

Read the [transaction steps](#a-turn-step-by-step), [admission and retries](#admission-and-retries),
[delivery](#delivery), [time](#time), [replay](#replay) and
[known limitations](#known-limitations) for the details.

## Contexts, workflows and instances

A context owns its tables and its workflows. On PostgreSQL it is one schema. A
workflow owns the meaning of its address: the command it takes, its answer and
refusal, and its deadlines.

An address finds an **instance** in each command. In a rooted context `at` keys
the instance by the root, and `under` by the root and a part. `apart` keys it by
an identity of its own. Turns of one instance run one after another. A root and its parts do
not share an automatic instance lock. Their database operations can still
conflict. The application authorizes tenant access.

Two workflows may write the same row, because one transaction covers every read
and write behind a decision. Each workflow must keep the domain's rules when it
runs by itself.

The names are the contract between releases and processes. Inside one process a
definition is also a value: an address of one definition used with a store of
another is the fault `Mismatch`, even if the names are equal.

## What a turn guarantees

A **turn** is one `runtime.submit`, or one delivery of queued work. On
PostgreSQL:

- **All or nothing.** The port's writes, the receipt, the work it queues, its
  deadlines and the removal of the item it consumed commit in one transaction.
- **A serial order.** The transaction is `SERIALIZABLE`. Everything the port
  loaded in it is covered, including absent rows and counts. If two turns have
  no serial order, PostgreSQL aborts one and Shire runs it again on fresh
  reads.
- **One outcome for each message ID.** If the ID has a receipt with the same
  workflow, instance and command, the recorded outcome is returned. Nothing is
  loaded and the rule does not run, even if the facts have changed. The same ID
  with anything else is `ReusedId`. A message over a [link](#links) is the same if
  its sender's text is.
- **Refusals are durable.** `Refuse(reason)` records the refusal and consumes
  the item. It saves nothing and queues nothing. So does a constraint that the
  decision [names](STORAGE.md#a-rule-that-every-writer-must-keep), if the save
  breaks it.
- **A failed attempt leaves no new receipt.** `Uncertain` means the caller
  lost confirmation while COMMIT was outstanding, including when a time
  limit expired. Retry with the original ID and command to resolve it.
  A failure in a later delivery step cannot undo an earlier remote commit.
- **The database gives the time.** See [Time](#time).

The memory store gives the same outcomes for turns one after another. It has no
concurrency, no retries and no quarantine. Its outlets are served only in a
[simulation](STORAGE.md#a-simulation).

### What Shire cannot check

A workflow's functions and a port's queries are the application's, and Shire trusts
them. The types keep a `load` from `wrote` and `each`, and a turn on a
[checked store](STORAGE.md#runtimechecked) finds a `load` that writes and a `save`
that keeps another state. Neither proves that the SQL is right.

- **Pure callbacks.** Shire runs `decide`, `evolve`, `react` and the codecs again
  on every retry and on replay. Do no I/O in them, read no clock and draw no
  random numbers. Use the command, the loaded facts and `now`. A checked store runs
  a rule twice and finds a difference between the two, and nothing else.
- **A complete rule.** A rule over shared rows holds only if every workflow
  that can break it loads them, or if the
  [database keeps it](STORAGE.md#a-rule-that-every-writer-must-keep).
- **What one query function does with its connection.** A port asks its
  queries through a handle, but each query gets the raw connection. So one can
  [write in a `load`](STORAGE.md#a-write-in-load). See
  [STORAGE.md](STORAGE.md#what-a-failure-in-a-port-becomes).
- **Other writers.** A program that writes a table a decision reads must use a
  serializable transaction, or a workflow.
- **A changed rule under the same revision.** Only the revision number and the
  message formats are compared.
- **Another system.** Whether a receiver deduplicates is up to it.
- **A copied database.** It has its original's identity until somebody
  [detaches it](OPERATIONS.md#a-copy-beside-the-original).

The engine is in `shire/internal/*`. Gleam does not stop another package from
importing it, but it is not part of the contract.

## A turn, step by step

The code is in [`internal/postgres.gleam`](src/shire/internal/postgres.gleam)
and [`internal/sql.gleam`](src/shire/internal/sql.gleam). Statements with a
fixed text are files in
[`internal/queries/sql`](src/shire/internal/queries/sql), from which Squirrel
generates the functions. The memory store runs the same rules over a value,
without steps 1 and 2.

1. Check the address and the ID, encode the command and find the instance. Wait
   for the instance's turn and then for a place in the context
   ([admission](#admission-and-retries)).
2. Open a serializable transaction, with its isolation level in the same
   statement. One more sets the limits (750 ms for a
   lock, and [for a statement](#the-limit-of-a-call)), the search path, and a setting that marks the
   transaction as this turn's own. It names no table, so it cannot wait.
3. One statement checks [the release](#the-release-fence), reads the clock,
   which is the turn's `now`, looks for the ID's receipt, and reads the
   deployment's identity. A matching receipt skips the decision. For a redelivered item, Shire also checks whether the queue still needs acknowledgment.
4. Claim the instance: insert or raise its row, and name this turn's receipt in
   it. A trigger checks at COMMIT that the receipt is there. For a delivery,
   delete the item. If it is gone, replaced or paused the delivery is
   `Obsolete`; before its due time it is `TooEarly`.
5. Run the port's `load`, then `decide`. If it accepts or owes, run `evolve`,
   `react` and the port's `save`. If the save breaks a constraint that the
   decision names, the attempt ends here and the turn starts again from step 2.
   The second time there is a savepoint before the save. If a named constraint
   breaks again, the turn goes back to it and has refused.
6. Insert the receipt, only if the transaction is still marked as the turn's
   own. A query function that ended the transaction is found here, or by the
   trigger.
7. If the turn owes its answer, open an obligation. If it settles, close those
   of its instance in one statement; if none was open, nothing commits. Queue
   work, replace and cancel deadlines, and commit.

A second turn with the same ID on another instance cannot commit: its receipt
meets the first one, it runs again, and step 3 answers.

## Why serializable

Two people are on duty, and one must stay. Both ask to leave at the same time.
Each turn reads two people and writes a different row, so a check of the written
rows finds nothing. A serializable transaction also covers what was read: if
both committed, no order of the two would explain it, so one runs again and is
refused. Two bookings that both find a room empty are the same case.
`examples/src/faults.gleam` forces both. If the first reads the people outside
its turn, both leave.

PostgreSQL may also abort turns that did not really conflict, above all on small
tables where it reads whole pages
([documentation](https://www.postgresql.org/docs/17/transaction-iso.html)).

## Where errors are caught

The type is [`shire/error.Fault`](src/shire/error.gleam). Unless the last column
says otherwise, nothing is recorded and the ID stays unused.

| Where | What | Result |
| --- | --- | --- |
| Compiler | A workflow with no port, or with a port of another backend, command, state, facts or change. A definition opened on the wrong store. A wrong command, key or answer type. A receiver that answers with a `Fault`. A `load` or `runtime.read` that uses `wrote` or `each`, and a transaction opened on a port's handle. | Does not compile. `scripts/rejections` checks invalid programs, each for its message. |
| `context.build` | A bad or duplicate name, an address with no workflow, a workflow for an address of another builder, an empty context | A `Problem`, and no definition |
| `runtime.open`, or the first call of a store from `runtime.unopened` | The schema is missing or does not match | `SchemaChanged`; without a connection, `Busy` |
| `runtime.open` | The pool started before the application `shire`, or another module took its [integer types](STORAGE.md#integers) | `Internal(reason)`, which says what to do |
| Every call of a store | A release or another Shire engine was applied | `SchemaChanged` |
| Input | An empty ID; an ID or key over 512 bytes; a NUL character anywhere in a command; a due time outside 0 to 2^63−1; a value that does not survive its codec | `Invalid` |
| Input | An address, or an effect's target, of another definition | `Mismatch` |
| Input | One deadline armed or cancelled twice in a turn | `DuplicateDeadline` |
| Input | Two events with one key and different texts, in a turn or while the first waits | `ReusedId` |
| Port | See [STORAGE.md](STORAGE.md#what-a-failure-in-a-port-becomes) | `Port`, `Constraint`, `Storage` or `Corrupt` |
| Port | The save breaks a constraint that the decision names with `Unless` | `Refused(reason)`, **recorded** |
| Stored text | A command, answer or refusal that the codec does not read back exactly | `Corrupt` |
| Decision | `Refuse(reason)` | `Refused(reason)`, **recorded** |
| Contention | Serialization failures, deadlocks or lock waits until the [limit](#the-limit-of-a-call) | `Busy` |
| Connection | None to be had, or lost before COMMIT was sent, until the limit. An exception in the driver counts as a lost connection. | `Busy` |
| Connection | It leads to a server that takes no writes, seen before the application's code has run | `Standby`. The connection is closed, so that the next one looks the address up again. |
| Connection | Lost, or the limit reached, while COMMIT was outstanding | `Uncertain`: **perhaps recorded** |
| Admission | Too many callers, or no place until the limit | `Busy` |
| Delivery | A ticket of another store; before its time, or behind [another item](#order); replaced, cancelled, paused, or resumed since it was read; no receiver; not acknowledged; no answer in the receiver's time; at the end of a [chain](#chains) that is too long | `Mismatch`, `TooEarly`, `Obsolete`, `Unbound`, `Unacknowledged`, `Unanswered`, `LongChain` |
| Delivery | The workflow at the other end of a link refused | `Refused("")`, **recorded**, and the reason only there |
| Copying an event | A subscriber that this process has linked has no row | `Unlinked` |
| Replay | The trace was pruned | `TraceExpired` |
| Every use of a message ID | Its receipt was [erased](OPERATIONS.md#erasing-a-person) | `Erased` |

`Internal(reason)` is a failure of the engine's own; its text is for diagnosis.
An exception in application code during `submit` reaches the caller, and nothing
commits.

### What a caller does with each result

| Result of `submit` | Action |
| --- | --- |
| `Ok(#(store, Accepted(answer)))` | Return the answer. |
| `Ok(#(store, Owed))` | Say that the obligation is recorded. `runtime.settlement` tells what became of it. |
| `Ok(#(store, Refused(reason)))` | Return the refusal. A new attempt needs a new ID. |
| `Error(Busy)` | The store has tried for the whole limit. Say that the request was not done, or send the same ID and command again later. |
| `Error(Standby)` | As after `Busy`. If it lasts, the address of the database is wrong. |
| `Error(Uncertain)` | Send the identical command under the same ID to learn the outcome. |
| `Error(ReusedId)` | Find out why two requests share an ID. Never change a command on a retry. |
| `Error(Erased)` | Stop sending it. It was decided once, and what it came to is gone. |
| `Error(SchemaChanged)` | Stop using this store. See [OPERATIONS.md](OPERATIONS.md#on-schemachanged). |
| Any other `Error` | Treat the request as not done, and repair what the fault names. |

`deliver` returns the same outcomes, with the answer or refusal as encoded text;
`codec.decode` with the address's codec reads it. `TooEarly` and `Obsolete`
need no action.

## Admission and retries

Admission is local to a VM and comes before a connection is taken
([`shire_admission.erl`](src/shire_admission.erl)). An instance runs one turn at
a time. A context on one pool starts with eight places and has between one and
sixteen, or as many as `runtime.places(store, at_most:)` allows. It gets fewer only while more than a third of its attempts are lost to
conflicts, and more while fewer are: one step for each twelve clean attempts,
of which a lost one takes back two. Turns that share no more than a page of an
index lose less than that, and narrowing for them costs more than their
conflicts. Turns that write one row lose half as soon as two run, and end up at
one or two. Clean turns beside them, such as a worker's, keep a few places more
open, which that row pays for ([measured](RESULTS.md#more-commands-than-a-context-serves)).

256 callers may use or wait for one instance or context, each until its call's
limit, and the next gets `Busy` at once. The worker has 256 of its own, and
while both wait, places go to them in turn. So a flood of callers takes at most
every second place from the worker, and the worker from them. An attempt that
follows a lost one, or a [broken constraint](#the-limit-of-a-call), was admitted
before: it goes in front, and no full queue refuses it. When a caller dies, its place is free.

This only improves throughput. Correctness between VMs rests on the database. If
the admission process dies, waiting callers get `Busy` and it starts again.

### The limit of a call

A call has one limit for all that it waits for: its turn on the instance, a
place, a connection, statements, locks, COMMIT, a receiver, and the pauses
between attempts. It is 10 seconds, or what `runtime.within(store, limit)` says.

Until then an attempt that met contention or lost its connection runs again,
after a pause of up to 0.1 s, and decides on fresh reads. One attempt has at
most 5 seconds of the limit. If they pass, the turn ends with
`Storage("57014")`, because it would take as long the next time.

PostgreSQL's `statement_timeout` does not limit COMMIT. So two things end an
attempt. The server cancels a statement after nine tenths of the time, and the
connection stays good. At the end of the time the driver closes the connection,
whatever it waits for. If COMMIT was outstanding then, it may still go through
in the server, and the answer is `Uncertain` and never `Busy`.
`examples/src/patience.gleam` holds a call at each stage.

Both need a host that is still there. One that vanishes closes nothing, and
PostgreSQL would keep its session with the locks of its turn. So the statement
that sets the other limits, before a transaction touches a table, also sets
`idle_in_transaction_session_timeout`: what is left of the attempt, a tenth of
that, and 0.1 s. It is longer than the attempt on purpose. A host that lives has
always ended the attempt before, so nothing changes for it. If a session does
end under a living host, that is a lost connection like any other.
[OPERATIONS.md](OPERATIONS.md#when-a-host-vanishes) says what this leaves open.

The second run after a [named constraint](STORAGE.md#a-rule-that-every-writer-must-keep)
belongs to the same call and its limit. It begins without a pause, in front of
those that wait for a place, and is not contention: it takes none of a worker's
attempts and does not count against the context's places. If the limit is over
before it, the answer is `Busy`.

Nothing stops the application's own code in a caller's process. A port that
computes for longer than the limit is not interrupted, and its turn does not
commit. What a worker delivers [is ended](#the-worker).

Two kinds of call have another rule:

- **A worker** gives up on contention after ten attempts, and begins none after
  5 seconds. An attempt that waited in vain for a lock counts as two, because it
  takes most of a second and the others a few milliseconds. An item that kept
  trying for 10 seconds would hold one of the worker's 16 lanes for as long. The
  queue offers the item again anyway.
- **A turn over a link** has what is left of the delivery that it is part of,
  and the worker's attempts if a worker delivers. It ends a little before
  the delivery does, so that its answer still arrives.

pog has no limit for the wait for a connection. Shire takes one from the pool of
`pgo` itself ([`shire_ffi.erl`](src/shire_ffi.erl)), so `gleam.toml` holds both
to the versions whose pool and connection it knows, and
`test/driver_check.gleam` fails if they look different.

## Shire's tables

| Table | Holds |
| --- | --- |
| `shire_journal` | One receipt for each message ID or delivered item: instance, workflow, command, time, outcome and trace. Of a turn over a [link](#links) also the digest of the message at its sender. |
| `shire_instances` | One row for each instance: the receipt of its latest turn. A turn writes it first, so two turns of one instance conflict. |
| `shire_obligations` | One row for each turn that owed its answer, and the turn that settled it, with the answer or refusal. Also who asked, the digest of what they asked, and the item that carried the reply. |
| `shire_pending` | Queued commands and deadlines, the worker's count of failures, the [line](#order) and place of a message that keeps an order, and how many turns [led to it](#chains). |
| `shire_erased` | The digest of the ID of each [erased](#erasure) receipt, and when that was written. |
| `shire_links` | One row for each outlet that a [link](#links) has served: its address, and whether an answer comes back. One row for each subscriber of an event: its name, the addresses that its listener has had, since when, and when it ended. |
| `shire_deployment` | One row: the identity in the IDs of work for an outlet and of events, and the name of a detached copy. |
| `shire_formats` | The message formats of each workflow, and the revision they belong to. |

**The journal's key is a number and then the ID.** Every turn looks its ID up
there and then adds a row. PostgreSQL tracks the lookup by index page, so with
the ID alone, IDs that sort by arrival bring all turns to one page, and turns
that share nothing conflict. The number is the first byte of the ID's SHA-256.
It puts neighbouring IDs on 256 parts of the index. More parts were no better,
and dearer.

PostgreSQL generates the number (`shard`), so no row can stand under a wrong
one, where a repeat of its message would not find it and would run again. A
number from Shire would be cheaper, and nothing would check it. A lookup by ID
alone still answers right, but reads the whole table: [how to look one up by
hand](OPERATIONS.md#one-receipt-by-hand).

The check that a claim has its receipt is a trigger and not a foreign key. A key
would also be checked for each receipt that an erasure deletes, which needs an
index on `shire_instances (turn)`, and every turn would pay for it. On one
machine a small turn took the same time either way, and with the key and its
index wrote 795 bytes of WAL instead of 645. After 100,000 turns of one instance
the table and its indexes held 4 to 5 MB instead of 25 kB.

Two views hold no data. Their names say which engine and which release the
schema is at: `shire_engine_1` and `shire_revision_<n>`.
[`shire/migration`](src/shire/migration.gleam) writes the files that make them.

`runtime.open` compares the catalog of Shire's own tables with what this version
expects: columns, types, defaults, collation, keys, indexes, the trigger,
durability and row-level security. An extra index that is not unique is
accepted. It does not see a `CHECK` constraint that somebody dropped, or a
trigger that somebody added. It then compares each workflow's formats with
`shire_formats`, and records them if the revision is new. It does not look at
the application's tables, or at pending work.
`examples/src/catalog_checks.gleam` has a case for each difference.

The schema may hold functions and operators of the application, such as a
trigger's. Shire's own statements do not resolve to them.

## The release fence

From the commit of a release that raises the revision, no turn of the old code
may read or write. The release renames `shire_revision_<n>` in the transaction
that changes the tables, and the first statement of every Shire transaction that
touches a table selects from both views by the names its code was built for.
Three properties of PostgreSQL do the work:

- **A name is looked up in the current catalog.** If it is missing, the answer
  is `SchemaChanged`, before anything was loaded or taken.
- **Reading a view locks its name until the transaction ends.** A rename waits
  for the turns in flight, and turns wait for a rename that is not committed.
  That wait is contention: more attempts, then `Busy`, which a worker does
  not count as a failure.
- **`pg_class`, read as data, follows the transaction's snapshot.** The snapshot
  can be older than a release committed a moment ago. The statement checks that
  its snapshot holds the name. If not, the transaction runs again.

`runtime.compare` is asked before a release, so it takes no fence. It reads the
views' names as data, in a transaction that cannot write.

`examples/src/release_fence.gleam` and `upgrade_safety.gleam` hold the evidence;
[FAILURES.md](FAILURES.md#releases) lists the cases, and what fails when a part
of the fence is taken away.

## Delivery

### Effects

`react` returns effects, and they commit with the turn:

- `workflow.send(to, command)` queues work that is due at once.
- `workflow.arm(deadline, command, due:)` queues work for a time, and replaces
  what this deadline still held. `workflow.disarm(deadline)` deletes it. A
  deadline is a value: `workflow.deadline(ctx, name, of:, to:)` declares it for
  one workflow and one target. **Each instance has its own.** Another instance
  cannot renew or cancel it; where that matters, let the target decide from the
  stored state.
- `workflow.publish(outlet, command)` queues work for another system.
- `event.announce(event, command)` queues one item, whoever listens.
- `workflow.in_order([…])` takes messages, from `send` and `publish`, and queues
  them so that they [keep their order](#order).

An effect has the command type of the workflow that returns it, so the compiler
refuses the deadline of a workflow with another command. If the two take the
same type, or the builder with the deadline was dropped, the first turn that
names it ends with `Mismatch`. `context.build` refuses two deadlines of one name
for one workflow, and a deadline of or to another builder's address.

What is stored for a deadline is its instance and its name. So the name is as
permanent as a workflow's: a deadline that waits under an old name is delivered,
and nothing cancels or replaces it.

The ID of a work item comes from its parent's ID and the effect's position, so
the same message always queues the same IDs. An event's ID comes from its name and
key instead, and a reply's from the turn that settles and the request that it
answers: a turn's ID that was erased and forgotten can settle another one. For an outlet and an event the deployment's
identity is part of it, so that a receiver can tell two deployments apart. The
trace keeps the identity, and a copied database replays its original's turns.

Inside a context a delivered item commits one turn at most, because the turn
deletes the item in its own transaction. A second delivery returns the receipt.
An item is tried until it commits, is paused, or a later turn replaces or
cancels it.

### The worker

The worker ([`shire_poller.erl`](src/shire_poller.erl)) looks for up to 16 due
items at a time, oldest first, and delivers them side by side in a page
([`page.gleam`](src/shire/internal/page.gleam)), one lane for each instance.
Commands for an outlet have one lane for each instance that the other context of
a [link](#links) would serve. For a receiver written by hand `runtime.connect` is
given a function from the command to a name, and each name has a lane. A lane
delivers its items in due order and stops at its first failure; it never holds up
another lane. There are never more than 16 lanes at once and never two of one
instance.

**A page looks as long as a lane is free**, and keeps what it found until there
is a place for it. So with work of many instances each look brings 16
deliveries. The looks take turns:

- **The front** goes from the oldest item to the end of the queue. An item of an
  instance that has a lane is passed over. The page remembers from where on the
  instance has such items.
- **What was passed over.** The page knows one place for each instance: no item of
  it that was passed over is before that. When the instance has no lane any more, a
  look begins there. Of several such instances the one with the oldest place comes
  first, and what the look goes through or finds counts for all of them. So they
  share the way. The place of an instance that has a lane does not move. Every
  second of these looks is for the instance whose turn it is. Otherwise one whose
  items fail and are due again would always be first. What another look finds of an
  instance before its place was reached is later in its order, and is passed over
  too. An item that is due again while its instance has a lane is looked for first,
  so an instance that never runs out of work comes back to it.
- **A walk** goes through what is behind the front, for items that are due there
  again or were committed late. One begins after each poll interval, and at once
  when a message is gone that another one follows. Beside deliveries it rests for
  nine times as long as its last look took, so it costs a tenth of one connection
  at most.

The front has every second look. So more than 16 instances whose items fail and
are due again at once do not keep every lane.

**How long an item waits depends on what is older and still queued, and never on
what others have behind it.** Say that an item was passed over and that its
instance is free:

- The first item of an instance that was passed over is right behind the
  instance's place, so the look that begins there finds it.
- A later one can be further on, because the page knows only one place. The way
  there goes in steps of 16 through what others have in between, which is older
  than the item.
- Instances that are free at the same time share that way. The looks for the
  oldest place take one pass for all of them, and those by turn are as many at
  most. 14 instances with 1,500 items of a slow one between theirs took 660
  looks, and one pass through that queue has 468. An instance whose delivery ends
  later goes from its own place, and may read again what they have read.
- Of the looks for such instances every second one is for the oldest place. The
  front has every second look of all, and a walk that is under way at most every
  second of the others.
- Then the item needs one of the 16 lanes.

An item that the front has not reached waits for the older ones only. One that is
due again behind the front waits for the next walk, which goes through all that is
older and still queued.

What a page holds is bounded: 16 items for each lane, one look's items that wait
for a place, and where it passed over 256 instances. With so many the front stays
where it is until there are fewer. At the end of the queue it stays for a poll
interval, where it finds what is new, or looks again when half of the lanes are
free. So a busy instance costs one query for every 16 items that it has waiting,
in each interval.

**The page owns every delivery.** Each runs in a process of its own, and the page
only waits for what these processes say. So the application's code cannot end the
page or another delivery, whatever becomes of it:

- **A delivery that dies** is a failure of its item, with the reason `died`. A
  process that a rule, port, codec, key function, mapping or receiver had linked
  itself to has failed, or somebody killed it. No code inside can catch that.
- **A delivery that does not return** is ended 13 seconds after it began, with the
  reason `did not return`. All that it does has a limit that ends within 10
  seconds: a turn's attempt loses its connection, a receiver's call is ended, and
  each turn of a link ends with the delivery. After that nothing of it can commit.
  So no delivery is ended that still could. A receiver's call that took its 5
  seconds is not meant: that is `Unanswered`, which is postponed and not counted.
- **The code that names an item's lane** is the application's too: a decoder, a
  mapping, a key function and the name that `runtime.connect` asks for. It has 1
  second for a look. If it dies or does not return, each item of the look is named
  by itself, and the one whose code fails so is not delivered: nobody knows whom
  it would overtake. It fails with the same two reasons. An exception there is no
  such case: the item has a lane of its own, and its delivery fails with `raised`.

These failures count like any other: the third pauses the item. The connection
and the place of a process that is gone are free again, and its instance has its
next delivery only once it is gone. The event `Called` comes at the end of a call,
so there is none for a delivery that was ended this way.

**This holds for a worker's deliveries only.** Shire ends no process of a caller.
In `submit` and `send_again` the application's code runs in the process that
called, or is linked to it. If it dies, the caller dies, and its place and
connection are free. If it does not return, the caller waits: its attempt has lost
its connection and can commit nothing, but the caller's place, and its turn in the
instance's queue on this VM, are taken until it ends.

So a page may go on for as long as there is work, and what a loop must notice is
noticed inside the page at once: a stop, a wake, a failed look or a fault of a
lane. After a fault or a stop it begins nothing more, and its last lane ends the
page. A worker that stops gives its pages 8 seconds. Then each page ends its
processes, also those whose code traps exits, and itself. The process of a
receiver's call ends with its delivery, whatever ends that. What a receiver
starts itself is the application's. `test/page_test.gleam` has each of these
rules without a database.

**There is no guarantee of order between items** for which no rule
[asked for one](#order). Within one lane an instance sees its items in due order,
but those of one turn are due at the same time and sorted by their IDs, which are
hashes, and a postponed item can be overtaken by later items of the same instance.

**One listener holds up no other.** 16 slow instances fill a page. So the
worker has one loop for the context's own work, one for each outlet, one for each
subscriber, and one for
each other context that may owe it a reply. Each has its own pages, its own way
back to the oldest item, and its own pauses. What they share is the machine, the
sender's 16 places and pool, and the 8 seconds in which a worker stops. While a
receiver is called, its delivery holds no place and no connection of the sender.

Within one outlet an item that keeps failing holds its own lane, at most about
5 seconds. Then it is postponed. The other instances, or names, go on beside it.
One name for all items is one lane for all: the application says so, and it is no
default. A worker never calls a receiver twice at once for one name, but two
workers can. An item whose name cannot be told, because the function raises, is not
offered.

A page whose look dies, or which is killed itself, is reported as `PageLost`, and
its items stay pending. No code of the application runs there. Its loop goes on
after a pause, and the others do not notice. If somebody kills a page, a delivery
whose code traps exits goes on without its limit. After a failed poll, also for
`SchemaChanged`, a loop tries again with a pause that doubles up to 30 seconds.
Several workers, on one VM or many, may serve one schema.

[OPERATIONS.md](OPERATIONS.md#quarantine-and-repair) says which failures are
postponed, which are counted, and when an item is paused.

### Order

The messages of `workflow.in_order` stand in the queue as a line: each row holds
the ID of the first, and its own place. **An item may go when no row of its line
with a lower place is left.** There is nothing else to keep: no state that an
operator could leave wrong by deleting a row, and one that is deleted from the
middle leaves the last behind the first.

- **The delivery itself looks**, whoever holds the ticket, and answers `TooEarly`.
  It looks before the turn and before a receiver is called. What was gone then
  stays gone, because one turn queues the whole line.
- **It looks in a transaction of its own, whose reads are not tracked.** In the
  turn, the look would be a tracked read of a part of the queue where strangers
  write. `test/chains_check.gleam` reads `pg_locks`: the turn of an item that
  follows another holds what any turn holds.
- **A poll leaves out what waits**, so it takes no place in a page and is never
  tried. An item without a line, and the first of one, is not looked up.
- **When an item of a line is gone, its worker wakes its other loops**, because
  the next one may be in the queue of an outlet. A loop with a page tells the
  page, which looks at once. If another process serves that
  queue, the next one goes at that worker's next poll.

### Chains

Each row holds how many turns led to it without a wait. A turn queues with one
more than its own item had, and a [link](#links) hands the number on. A command
begins at 0, and so do a deadline that lies after its turn, an item that an operator
resumed, and an imported event. An item above 100 is not delivered: the worker
pauses it at its first try. A `deliver` by hand gives `LongChain`, and a simulation
ends with that fault. The number is in no receipt, and a replay does not know it.

A ticket holds only while the item has the number it was read with. Otherwise one
from before a resume would hand on the old count, and the next item would be paused
at once.

### Telemetry

Each call of a store that is `runtime.observed` sends one typed event
(`shire/telemetry`) when it has given back its connection and its place. The
call marks its stages on a stopwatch with one hand, so the parts of `Spent` are
the whole call.

The event goes to one process that the application supervises. The sender never
waits: if a thousand events are queued, or nobody has the name, the event is
dropped and counted. So a handler that raises, hangs or is slow costs events,
and no turn or delivery waits for it (`examples/src/observed_cost.gleam`).

An event holds no command, answer, message ID, instance key, or text of a port
or a receiver: it goes to logs and metrics that more people read than the
database. A fault is a name, with the SQLSTATE or the constraint. So is a refusal
by a named constraint, `RefusedBy(constraint)`.

### Outlets

Delivery to an outlet is **at least once**. The worker:

1. checks in a transaction that the item is still pending, due, and the one that
   was read;
2. calls the receiver outside any transaction, for at most 5 seconds of the
   delivery's limit;
3. on `Ok(Nil)`, runs the turn that consumes the item and records it.

After a crash between 2 and 3 the receiver is called again with the same ID, and
two workers can call it at the same time.
[OPERATIONS.md](OPERATIONS.md#outlets) says what a receiver must do.

A receiver answers with its own type, `error.Declined`, and a delivery returns
that as `Unacknowledged(declined)`. So nothing a receiver says is taken for a
failure of the context that sent the command. A receiver that is not back in its
time gives `Unanswered`: it may have done its work, and no COMMIT of the sender was
under way.

### Links

This sequence follows a request that the recipient takes now and answers
later. Each commit belongs to one context. The workers may restart between
any two steps. The sender's worker fetches the late reply.

```mermaid
sequenceDiagram
    participant A as Asking context
    participant W as Asking worker
    participant B as Responding context
    A->>A: Commit command, receipt and outgoing request
    W->>B: Deliver request with stable ID
    B->>B: Commit Owed and open obligation
    B-->>W: Owed
    W->>A: Record delivery and consume outgoing item
    B->>B: Later turn settles and queues reply
    W->>B: Fetch reply for this asker
    W->>A: Submit reply as a new turn
    A-->>W: Recorded outcome
    W->>B: Acknowledge reply
```

If the worker stops after committing the reply in the asking context but
before acknowledging it, the responder can offer it again. The retained
receipt at the asker makes the repeated delivery safe. A
[restore](OPERATIONS.md#recovery-checklist) can remove that evidence.

A link (`shire/link`) takes the place of an
[outlet receiver](#outlets). During the receiver call it runs these turns,
each in a transaction of its own.

1. In the other context, submit the mapped command under the outlet's ID.
2. For a `request`, submit what was recorded there, an answer or a refusal, to
   the reply's address in the sending context, under the same ID with `:reply`.

If the answer is owed there is no second turn yet. The turn that settles the
obligation queues one reply for each request, under a name that holds the
asker's context, deployment and outlet. The worker of the asker reads the other
context's queue for that name, submits the reply as in 2, under the ID that it
would have had at once, and consumes the item there. If the asker has lost its
request, or has another one under its ID, the reply is paused in the other
context's quarantine.

**An outlet's link is fixed from its first use.** What the outlet has sent, what
still waits in it, and who owes it an answer all belong to one address: behind
another one a message that was sent before would be new, and an owed answer would
wait where nobody asks for it. So the first `runtime.link` writes the address, and
whether an answer comes back, to the sender's database. A link to another address,
or of the other kind, is refused at the start. Of two processes that link at once
one writes and the other is held to it. Nothing moves an outlet: another address is
another outlet. A receiver written by hand is not recorded, so one may finish what
waits for an address that is gone.

**A message is the same if its sender's text is the same.** The receipt in the
other context keeps a digest of the text that stands in the sender's queue, before
the mapping, with the name of the outlet or subscriber. Under the same ID and
digest the recorded turn is returned, whatever address, instance and command the
link would make of the message today: a release may change the mapping while
messages are on their way. Another digest is `ReusedId`, also where the mapping
makes the same command of both: one who types a request in again with another
amount must hear of it. The digest is no part of the ID, or the two would both
run.

The receipt of a reply's turn keeps a digest too: of the request's digest and what
came of it. So a reply that is worded in another way today is still a repeat, and
one that says something else is not. A reply that was owed carries the request's
digest back, and the asker takes it only for the request that has it. The digest
waits beside the asker's name in `shire_obligations`, so the turn that settles
reads nothing more, and it goes with the request when that is erased. If one of
two messages came without a link, both have only their commands, and those are
compared.

A request may come again when its reply was taken long ago, from a sender that
was restored to a time before. So the first turn, when it finds a receipt that
owed, also looks at the obligation. If that is settled, the settlement goes back
as in 2. If it is open and has no asker, whoever asks now becomes its asker. The
queued reply has the same ID, so one of the two is a repeat.

Step 3 then consumes the item. Its receipt says `Refused` if the other context
refused the command, and never why: the reason stays there. So does the receipt of
a late reply, if the asker refused it. The item is delivered either way. A delivery that stops anywhere starts again from
the first turn, and each turn that had committed returns its receipt. So each
command and each reply is decided once, and between two commits one context
knows what the other does not. A refusal on either side is a recorded outcome
and ends its step. No connection is held from one step to the next, so both
contexts may share a pool.

A fault of the other context is its answer, `Unacknowledged`: postponed if a
later attempt can clear it, and counted otherwise
([OPERATIONS.md](OPERATIONS.md#links)). A fault in the reply's turn is the
sending context's own. A mapping function that raises is `CallbackFailed`.

A link needs no answer from the other context to be made. With
`runtime.unopened` that context's store makes the checks of `open` in its first
call, before anything runs there, and again in the next call after a failure. So
a sender starts and serves its other listeners while one is away or at another
release. A link between the wrong definitions is refused at once.

PostgreSQL and the simulation take the steps, the mappings and the IDs from the
same code.

### Events

An event passes three transactions, and each does one thing:

1. **The turn** queues one item under an ID that follows from the event's name, its
   key and the deployment. It reads neither the subscriptions nor whether the event
   was announced before, so it costs the same for any number of listeners and
   meets no other turn there. `event_check` reads its locks in `pg_locks`.
2. **The copying**, by a worker, reads the subscriptions in the database and queues a
   copy for each that has not ended, in one transaction with the receipt that names
   them. A copy's ID follows from the event's ID and the subscriber's name.
3. **The delivery** of each copy is that of a [link](#links), in a queue and a loop
   of its own.

**The copying goes by the database, not by what its process has linked.** So a node
of an older release, which does not know a new listener, copies for it too. That
is why a listener is served from the commit of its subscription on, and why no old
node has to stop first. `scripts/event_race` runs two releases and kills both.
Its control goes by the links of the process, and loses orders.

**A linked subscriber without a row stops the copying.** A link writes the row, and
no operation deletes one, so then the database is another one than the process
linked: a backup took its place. Other subscriptions, which this process may not
know, can be missing with it, and an event that is copied now would never reach
them. So nothing is copied, for nobody, with `Unlinked`. That is not counted, and the
next link clears it. The copying has the rows before it anyway, so the look costs no
query.

**The subscriptions are read in the copying's snapshot.** A copying that was open when
a subscription committed does not know it. Nobody waits for that: an import after
the subscription finds the event in the application's own table, because the turn
that announced it committed there.

**An import is the same copying from another source.** It reads a page of the
application's tables, makes the IDs from the keys, and queues what has no pending
item, receipt or digest, in one serializable transaction. So beside a live copying
one of the two is a repeat.

**An erasure waits for the imports under way.** An import that had read a person and
not yet queued the event would bring them back after the erasure looked. So an
import takes a lock on `shire_links` before its snapshot, and an erasure
first takes one that waits for it. An import that begins later reads the
application's tables after the person's rows went. A copying needs no such lock: it
moves an item from one queue to others in one transaction, and `erase` finds
either the event, its copies, or its receipt.

**A discard belongs to one ending.** It deletes in pages, and each page reads the
subscription again: it locks the row and goes on only if the ending is still the one
that the call found. So a subscription that begins again waits for the open page, and
no later page touches its copies. An ending is later than any before it, whatever the
clock does, so its time names it.

**A subscriber's name is its identity**, as an outlet's is. Its queue and the IDs of
its copies follow from the name in the code, so they are the same again in a
database that was restored from before the subscription. A name that could change
would need a first one beside it, which only the lost row had.

**A subscription has one address, and remembers the former ones.** So a wrong link is
found when a process starts, and the nodes of an older release still start after a
move. All links to an event are judged in serializable transactions that read all
of its subscriptions, so of two processes that begin at once with different code,
one writes the row and the other is held to it.

## Time

No caller passes a time. An application sees each as a `Timestamp` of
`gleam_time`, and each length as a `Duration`. Shire's tables and its traces
hold milliseconds since 1970.

- **PostgreSQL** stamps a turn with the clock of the database server, in whole
  milliseconds, read in step 3. It is the decision's `now`, the receipt's time,
  and the time that due work is compared with. Turns of one instance follow
  each other, so their times do not decrease, unless the server's clock steps
  back ([OPERATIONS.md](OPERATIONS.md#time)).
- **Memory** has a clock that starts with 1970. `runtime.at` moves it, and only
  forward.
- **A `due` with a finer part is rounded up** to the next millisecond, so the
  turn that takes the deadline never sees a `now` before the time that was
  asked for. Lengths, and the time given to `runtime.at`, are rounded up too. A
  `due` before 1970 or past what a `bigint` of milliseconds holds is `Invalid`.

## Replay

`runtime.replay` and `replay_delivery` run the current `decide`, `evolve` and
`react` on what a turn recorded, and compare the reply, the state after and the
effects. They read none of your tables, write nothing and call no receiver.

| Answer | Meaning |
| --- | --- |
| `Reproduced` | The current rules come to the same result. |
| `Diverged` | They do not, and all that the record says can be read. |
| `InsufficientEvidence` | The turn's port was not `recorded`, or the turn ran at another revision or number of the rules, or in other formats. |
| `NotRecorded` | There is no turn with this ID. |
| `Error(TraceExpired)` | Its trace was pruned. |
| `Error(Erased)` | Its receipt was erased. |
| `Error(Corrupt(what))` | The record cannot be read: `journal` for the evidence, the state after or the effects, `receipt` for the reply, or the text that a format of this definition does not read, such as `answer of order`. |

A record is read only when the rules come to something else, because equal text
was not damaged. Damage that leaves readable text, such as another number, still
looks like `Diverged`. A turn at another revision is not looked at.

Whatever replay answers, the ID still returns its recorded outcome, or
`Erased`.

## Erasure

`runtime.erase` deletes a receipt and writes the digest of its ID into
`shire_erased`, in one statement. A turn, an audit and a link look in both tables
in one statement, so a message is found whether its receipt was erased or not.

The digests have a table of their own because every turn looks for one.
PostgreSQL tracks that look by page, or by table while the table is small, so
turns that have nothing to do with each other read the same place. In
`shire_erased` no turn writes there. Among the receipts one would, and the others
would run again. The erasure itself runs at `REPEATABLE READ`, where PostgreSQL
does not track its reads: a serializable one reads all of `shire_obligations`,
and stopped both turns beside it.
`test/erase_check.gleam` holds two turns still and reads `pg_locks`, with controls
for both.

**A message that is decided while its earlier receipt is erased does not run
twice.** Suppose that a repeat began before the first turn committed, and found
neither a receipt nor a digest. The first turn commits and is erased, and
neither the instance's row nor the ID is left to collide with. But each of the
two turns looked for the receipt that the other one writes, and PostgreSQL
refuses the second for that. It runs again and hears `Erased`.
`test/erase_check.gleam` forces this order. Its control runs the same statements
at `REPEATABLE READ`, and the message runs a second time.

- The pending work is read first and the receipts after it. An item that is
  delivered in between is then found as a receipt.
- `about` runs outside any transaction. So the statement that deletes compares the
  ID, workflow, command and time with those that `about` was given, and looks once
  more whether something of the receipt waits. If one of the page is left over,
  the page is read and judged again.
- A receipt goes in one statement with what it owed, the receipt of the reply
  to that, and its instance's row. A reply's text names its request, so the reply
  to another one is never taken for it. If the turn had settled a request that stays,
  that settlement names it by the digest.
- The responder keeps an obligation while it owes an answer. On the asking
  side Shire infers a request from the outlet's link kind and first-link
  time. It looks for a reply receipt or its digest under the derived ID.
  A clock reversal or a change from a manual receiver can make this inference
  wrong. [Check both sides before erasure](OPERATIONS.md#erasing-a-person).
- So an answer goes only with its request. If the digest of an answer were
  forgotten and its request stood, that would have no answer again.
- A link's step that meets `Erased` is done if nothing depends on what it came
  to: a message without a reply, a reply that was taken, or one to a request that is
  erased. The last case assumes the answer was already taken. If the
  classification above was wrong, the late reply can disappear.
  A request that still needs an answer is rejected and quarantined.

## Known limitations

- Restoring one database can lose receipts, change outgoing identity or
  expose a later ordered item before its predecessor has been recovered.
  `send_again` uses the current receiver. Follow the
  [recovery checklist](OPERATIONS.md#recovery-checklist) before resuming traffic.

- There is no transaction across contexts. Outlets deliver at least once.
- A copy of a database that sends beside its original, and was not
  [detached](OPERATIONS.md#a-copy-beside-the-original), can make the receiver
  take one command for another, without a fault.
- A reply waits in the context that owed it for as long as the asker has no
  worker, or no longer has the link.
- Only the messages of one turn can keep an [order](#order). Those of two turns
  have none, and orders and inventory need none: in
  34 of 500 explored schedules a cancellation overtook its confirmation, and
  every rule held. The sign to build ordered streams is a consumer that reads another
  context's changes one after another.
- A circle through a receiver written by hand is not found, because the number of
  turns is not handed to it.
- Messages that wait for another one cost each poll of their queue a look, about
  1 µs each: see [RESULTS.md](RESULTS.md#an-order).
- Work for a context that stays at another release, or whose address stays on a
  standby, waits for as long as that lasts. It is never quarantined.
  `runtime.queues` shows it with its reason.
- An outlet has one receiver. An event has any number, and brings back no answer.
- Events and their copies have no order, and none is kept for a listener that
  subscribes later.
- A second event under a used key is found by its copying, not by the turn that
  announces it, unless that turn announced the first too, or it still waits.
- Nothing ends a subscription but an operator. Copies for a listener that is gone
  add up until then.
- A node that cannot reach a listener, or has old code for it, postpones items
  that another node could have delivered at once.
- Every new revision interrupts service until the new nodes run.
- `shire_journal` and `shire_instances` grow without bound, unless the
  application erases by age and then forgets.
- An erasure finds a person by the commands. It does not reach files, backups or
  other contexts ([OPERATIONS.md](OPERATIONS.md#retention-and-erasure)).
- A wrong `save` is silent in production. `runtime.checked` is for tests.
- Any caller can submit to an address that is meant for deadlines only, unless
  its command holds a value of an opaque type, as [the lending tutorial](TUTORIAL.md#the-rules)
  shows. Shire does not say in a turn who sent the command.
- An effect whose target belongs to another definition is found by the turn that
  produces it, not by `context.build`.
- `codec.upgrade` expresses one step after `codec.initial`, and its new codec
  stays as it is. A new case in `codec.variants` or `codec.enum` has no such limit
  as long as the codec is not inside a `codec.upgrade`.
- `SchemaChanged` does not say what differs. `runtime.compare` does, except
  which of Shire's own tables was altered.
- A simulation runs one turn at a time, so it finds no race and runs no SQL.
- An event of a delivery does not say how often the item had failed before.
