# Operating Folio on PostgreSQL

Practical notes for running a Folio context in production. The
[design](DESIGN.md) states the guarantees behind them. Where a statement
rests on a test, the test is named. None of this has been exercised in a
real deployment yet; see [RELEASE.md](RELEASE.md).

## Deployment: migrate, then open

This section is for a context with mapped tables, which `runtime.migrate`
installs. A context with written ports is installed by its migration files
(`STORAGE.md`, section 9) and never calls `migrate`. `open`, the release fence
and the grants on Folio's tables are the same for both.

Each release has two steps.

1. **Migrate**, as the schema owner, during deployment:
   `runtime.migrate(definition, pool)`. It installs the schema on first use
   and afterwards only adds what the definition declares and the
   installation lacks. It is safe to run repeatedly and from several
   deployers at once; concurrent runs serialize on a per-schema advisory
   lock (`examples/src/migrations.gleam`). A failure rolls back everything,
   DDL included.
2. **Open**, as the application role, at start:
   `runtime.open(definition, pool)`. It runs no DDL. It refuses with
   `SchemaChanged` unless the live catalog, the recorded tables and formats
   and the database's revision match the definition
   (`examples/src/deployment.gleam`, `examples/src/catalog_checks.gleam`).

Use a dedicated schema per context, UTF-8, and a database role you trust.

### Rolling deploys

For a release that only adds tables, workflows or outlets and keeps
`context.revision`:

1. Migrate the new definition while old instances keep running. Old handles
   keep serving every contract they declare.
2. Grant the application role access to any new tables (see
   [Database roles](#database-roles)).
3. Replace instances. Until a new instance runs, work addressed to a new
   workflow waits in `folio_pending`. Old workers do not fetch it; `backlog`
   counts it.

To roll back, deploy the older release. Its definition is a subset of the
installation, so it opens; migrating it again changes nothing. No schema
rollback is needed. Work queued for workflows only the newer
release declares stays pending until the newer release runs again.

A release that removes a workflow leaves it recorded. Pending work for it
then waits forever, because no handle declares it. Drain that work before
removing the workflow.

A Folio upgrade that installs a new engine is different. Once it is migrated,
every running handle built with the older Folio refuses every transaction with
`SchemaChanged`, and the older release can no longer open the schema. Plan that
upgrade as a stop of all old instances. Releases built before the fence
existed, such as the 0.1 baseline, are not fenced; stop them before migrating.

### Releases that raise the revision

Raise `context.revision` when old code must not write beside the new. The
release's migration renames the view `folio_revision_<n>`, in the transaction
that changes the tables. From its commit, every handle of the old revision gets
`SchemaChanged` from every call, its worker reports `Unavailable(SchemaChanged)`,
and nothing it refused is recorded: resubmit the same IDs to the new release.
Its pending work stays for the new release's workers.

- Before the release, ask the new code for
  `runtime.unreadable(definition, pool)`. It lists the ID and workflow of each
  pending item the new code could not take, and works before the release. Ask
  again once the old nodes have stopped. Before a down, ask the old code the
  same way. It reads all pending work, in pages of 500.
- The rename waits for transactions in flight, and new ones wait behind it.
  Callers get `Busy` while that lasts, and workers count no failure. Set a
  short `lock_timeout` in the migration and run it again if it expires. A
  caller can wait long for its `Busy`: up to five attempts, each of 750 ms
  plus its admission.
- A release that rolls back changes nothing: waiting calls are then served.
- To go back, run the release's down and deploy the older code.

`examples/src/upgrade_safety.gleam` and `examples/src/release_fence.gleam` run
these cases, the second with a name held for 7 seconds.

### Locks during migration

The migration transaction uses a five-second lock timeout. Creating a new
table takes no lock on existing tables. Adding a child table whose parent
already exists adds a foreign key, and PostgreSQL then blocks writes to the
parent until the migration commits. Engine upgrades alter Folio's own
tables and need exclusive locks on them. Raising the revision renames a view
that every transaction reads, so it waits for the running ones. Under load, a migration that cannot
take its locks retries a few times and then returns `Busy`; run it again.

### Adopting a large journal of 0.1

The `adopt` file builds an index over the journal of a 0.1 installation, and
one statement of a migration may take 4 seconds. Building it took 0.6 s for a
million small turns and 9 s for ten million on one machine. A file that takes
longer fails whole and changes nothing. For a journal of more than a few
million turns, run its two slow statements first, as the schema owner, with
the fleet stopped and no limit. This is for the schema `legacy`:

```sql
SET statement_timeout = 0;
ALTER TABLE legacy.folio_journal
  ADD COLUMN IF NOT EXISTS recorded_at timestamptz NOT NULL DEFAULT statement_timestamp();
CREATE INDEX IF NOT EXISTS folio_trace_age
  ON legacy.folio_journal (recorded_at, id) WHERE trace::text <> 'null';
```

Then apply the `adopt` file: it finds both and takes milliseconds. 0.1 still
runs on a schema prepared this way. An installation of `125af44` has both
already.

## Database roles

The schema owner runs `migrate`. It needs to create the schema (or own an
existing empty one) and create tables in it.

The application role needs no DDL. These are the grants the gate uses for
the `reminders` context in [`examples/src/deployment.gleam`](examples/src/deployment.gleam):

```sql
CREATE ROLE pilot_app LOGIN;
GRANT USAGE ON SCHEMA pilot TO pilot_app;
GRANT SELECT ON ALL TABLES IN SCHEMA pilot TO pilot_app;
GRANT INSERT, UPDATE, DELETE ON pilot.counts,pilot.started,pilot.folio_instances,pilot.folio_pending TO pilot_app;
GRANT INSERT ON pilot.folio_journal TO pilot_app;
GRANT INSERT, UPDATE ON pilot.folio_formats TO pilot_app;
```

and for the pilot's case desk in [`scripts/check`](scripts/check):

```sql
CREATE ROLE desk_app LOGIN;
GRANT USAGE ON SCHEMA casedesk TO desk_app;
GRANT SELECT ON ALL TABLES IN SCHEMA casedesk TO desk_app;
GRANT INSERT, UPDATE, DELETE ON casedesk.cases, casedesk.folio_instances, casedesk.folio_pending TO desk_app;
GRANT INSERT ON casedesk.folio_journal TO desk_app;
```

- `SELECT` on every table covers reads and receipts, `folio_versions`, which
  the application role only reads, and the two views of the release fence. A
  grant on a view survives its renaming.
- `INSERT, UPDATE` on `folio_formats`: the first `open` at a revision records
  each workflow's formats. The desk above opens without it only because
  `migrate` recorded them for the owner.
- `INSERT, UPDATE, DELETE` on the domain tables, `folio_instances` and
  `folio_pending` covers turns, delivery, failure counting and `resume`.
- `INSERT` alone on `folio_journal`: receipts are never changed by turns.
- `runtime.prune_traces` updates `folio_journal`, so the application role
  above cannot run it. Run it as the owner or a separate maintenance role
  with `UPDATE` on `folio_journal` (`examples/src/release_fence.gleam`).
- `GRANT … ON ALL TABLES` covers only tables that exist when it runs. After
  a migration that adds tables, grant on them before instances that use them
  start, or set default privileges for the owner. (Not exercised by a test.)

Keep everything else out of the schema. `open` refuses a schema that
contains any function or operator, because one could take precedence over
`pg_catalog` in Folio's SQL. Triggers and check constraints are not checked;
a trigger can change outcomes behind Folio's back.

## Supervision tree placement

`folio` is an OTP application. Its supervisor `folio_sup` runs the
admission manager; Gleam starts it before your `main`, and the first
transaction starts it if your release did not
(`examples/src/supervision.gleam`).

In your own tree, start the `pog` pool first and the delivery worker after
it, under a rest-for-one supervisor, so a pool restart also restarts the
worker. Open the store inside the worker's start function, so every restart
re-validates the schema. From [`pilot/src/pilot.gleam`](pilot/src/pilot.gleam):

```gleam
let worker =
  supervision.worker(fn() {
    case runtime.open(desk.definition, name) {
      Ok(store) ->
        runtime.supervised(store, settings.poll_ms, observe).start()
      Error(f) -> Error(actor.InitFailed(fault("open")(f)))
    }
  })
  |> supervision.timeout(10_000)
supervisor.new(supervisor.RestForOne)
|> supervisor.restart_tolerance(intensity: 5, period: 30)
|> supervisor.add(pog.supervised(config.pool(settings, name)))
|> supervisor.add(worker)
|> supervisor.start
```

- `runtime.supervised(store, poll_ms, observe)` returns a child
  specification with a ten-second shutdown timeout. On shutdown the worker
  finishes the deliveries in flight, for at most 8 s; undelivered work stays
  in PostgreSQL.
  `poll_ms` must be 1 to 60,000, and every outlet must be connected, or the
  child fails to start.
- `runtime.start(store, poll_ms)` starts a linked one-for-one supervisor
  with one worker and no observer; `runtime.stop(started.data)` stops it. Use it for a
  single context or in tests.
- Add one worker per context. Several workers, on one VM or many, can serve
  one schema; they race safely (`examples/src/automatic.gleam` runs two).
- The observer runs in one process per worker, one event at a time, so it
  never holds a delivery, and several lanes never call it at once. Its
  exceptions are caught and ignored (`examples/src/runtime_checks.gleam`).
  If it falls 256 events behind, further events are dropped and counted,
  and it receives `Dropped(n)` before its next event; a slow or hung
  observer loses telemetry, never delivery. If its process is killed, a new
  one takes over and the events queued for the old one are lost
  (`examples/src/delivery_pages.gleam`).
- On stop, a worker starts no new poll and no new item, waits up to 8 s for
  the page in flight and then kills it. Unfinished work stays pending and is
  delivered later; a receiver that was killed mid-call is called again under
  the same ID.

## Pool sizing and backpressure

On one VM, Folio admits at most 16 concurrent transactions per pool and
schema: it starts at eight, halves on each serialization conflict and grows
again after clean attempts. Turns, deliveries, `inspect`, `backlog`,
`quarantined` and `now` all pass through this limit. A pool larger than 16
does not add concurrency for one context on one VM; it can serve other
contexts that share the pool. Each instance key admits one turn at a time.
A delivery worker runs the lanes of a page concurrently, one per instance,
so one worker can hold up to 16 connections at once (a page's size). Its
turns pass through the same admission limit as callers' turns and compete
with them for it and for the pool: size the pool for callers plus 16 per
worker on the VM, or expect `Busy` for callers while a worker drains a
backlog, and deferred deliveries while callers are busy.

`Busy` is the backpressure signal. A caller gets it when a lane already
holds 256 callers, when admission takes longer than five seconds, when five
attempts all conflict or lose their connection before COMMIT, when the pool
cannot provide a connection, or while the admission manager restarts. Back
off and resubmit the same ID and command, with a bounded retry budget.

Keep the pool's `queue_target` and `queue_interval` at the driver's defaults. A
turn then waits at most about 2.5 seconds for a connection before it is tried
again. The driver closes a connection five seconds after it was asked for, so
with a longer queue a turn that mostly waited can end with `Storage("57014")`,
which a worker counts as a failure.

### Telling failures apart

| What happened | What the caller or operator sees | What to do |
| --- | --- | --- |
| Business refusal | `Ok(Refused(reason))`, `ReferenceViolation` or `InvariantViolation`; durable | Report it. The same ID always returns it; a new attempt needs a new ID. |
| Transient contention or a lost connection before COMMIT | `Busy`; nothing committed | Back off and resubmit the same ID and command. |
| Unknown commit | `Uncertain`: the connection failed while COMMIT was outstanding | Resubmit the identical command under the same ID; the receipt answers whether it committed. |
| Receiver asked to retry | `Delayed(id, workflow, Unacknowledged(RetryLater(reason)))`; not counted | Nothing, unless it repeats for long: then look at the destination. |
| Receiver rejected, or the item failed deterministically | `Delayed(…)` with the fault, then quarantine with a reason after three counted failures | Repair, then `runtime.resume(store, id)` (see [Quarantine and repair](#quarantine-and-repair)). |
| A release was committed, or the schema does not match | `SchemaChanged` from every transaction of the handle; `Unavailable(SchemaChanged)` from the worker | Stop using the handle and reopen with a matching definition (see [On SchemaChanged](#on-schemachanged)). |

Each transaction has a 750 ms lock timeout and a five-second statement
timeout. [RESULTS.md](RESULTS.md) has one-machine measurements of latency
under these limits.

## Monitoring

| Signal | Source | Watch for |
| --- | --- | --- |
| Backlog | `runtime.backlog(store)`: `pending` (all items, including paused and future ones, for every workflow in the schema), `due` (eligible now), `paused`, `oldest_due` | `due` or `now - oldest_due` growing: delivery is falling behind. `paused > 0`: quarantined work. |
| Quarantine | `runtime.quarantined(store, limit)`: ID, workflow, due time, failure count and reason; no payload | Any entry. |
| Worker events | The `observe` callback of `runtime.supervised` | `Delayed(id, workflow, fault)` repeating for one ID; `Unavailable(fault)`, which means polling itself fails, or `Internal("delivery page")` when a page died; `Dropped(n)`: the observer fell behind and lost `n` events; `Processed(id, workflow, late_ms, outcome)` lateness, and refusals or violations in `outcome` (encoded text) for delivered work. |
| Delivered turns | `runtime.audit_delivery(store, id)` with the ID from an event or `quarantined` | What a delivered item's turn read, wrote and recorded, including its outcome. Sensitive application data. |
| Callers | Your own counters of `Busy`, `Uncertain` and other faults | A sustained `Busy` rate. |
| Clock | `runtime.now(store)`: the database time turns are stamped with | A step against the hosts' clocks (see [Time](#time)). |

`late_ms` is the delivering turn's database time minus the item's due
time. It covers the whole wait: queue wait before a poll fetched the item,
the wait behind earlier items of its lane, and, for an outlet, the
receiver call, since an outlet's consuming turn runs after its receiver
returns. It does not cover the commit or the observer. To tell those
parts apart, compare `oldest_due` from `backlog` (queue wait), the
receiver's own timing of its call, and `late_ms` (up to the turn's start);
an outlet's acknowledgement is the turn that `Processed` reports.

`backlog`, `quarantined`, `resume` and `prune_traces` need a PostgreSQL
store. They and `now` run transactions, so a fenced handle gets
`SchemaChanged` from them too.

## Time

Every turn is stamped with the database server's clock, in Unix
milliseconds, read inside the turn's transaction. Callers pass no time, so
no caller's clock, skew or bug can move a workflow instance's time
backwards: turns on one instance record times that do not decrease, and
due work is judged against the same clock that records it.

That clock is still the server's wall clock, and Folio trusts it:

- A clock step on the server (a manual change, or an NTP correction that
  steps rather than slews) moves every turn's time with it. A step back can
  make a later turn on an instance record an earlier time than the one
  before it, and work becomes due later than intended; a step forward makes
  deadlines fall due early.
- A failover or restore to a host whose clock differs moves time by the
  difference, in either direction.
- There is no per-instance monotonic check. Folio does not compare a turn's
  time with the instance's previous one, so a rule that must never see time
  run backwards should not depend on wall-clock order alone.

Keep the database hosts' clocks synchronised and slewed, and treat a large
jump in `runtime.now(store)` against the application hosts' clocks as an
incident.

## Quarantine and repair

The worker counts a delivery failure that retrying cannot fix: corrupt data,
an exception in a receiver, a decoder, a key function or a rule, a missing
protected row (`MissingRow`, reason `guard`), a contract mismatch, invalid
input, a receiver's rejection (reason `rejected <its reason>`), or a
`Storage` or `Internal` fault that is not transient (reason
`storage <text>`), or a written port that broke its contract (reason
`port <text>`). After the first and second counted failures the item
waits 100 ms and then 200 ms; the third pauses it. Otherwise the reason is
one of `corrupt`, `callback`, `guard`, `contract` or `invalid`. Transient
faults (`Busy`, `Uncertain`, and `Storage` of a connection, resource,
shutdown or serialization class) and a receiver's `RetryLater` are retried
without counting.

1. List items with `runtime.quarantined(store, 100)`.
2. Find the cause. The listing has no payload. The command is in
   `folio_pending.command` and may be sensitive; read it as an operator only
   when needed.
3. Repair it: fix the data, deploy a fixed release, or connect the outlet.
4. Resume each item with `runtime.resume(store, id)`. It clears the failure
   count. If the item is not paused any more it returns `Obsolete`.

Releasing an item from quarantine with `resume` makes it due at once
under the same ID, so a receiver that had acted before its rejection, or
before a timeout, sees the same ID again and must deduplicate.

A quarantined item does not block other items. A later turn that arms the
same slot replaces it and clears its failures; `disarm` deletes it.
`examples/src/automatic.gleam` quarantines a corrupt row, repairs it with
SQL, resumes the item and delivers it.

Repairing domain rows with SQL bypasses Folio: no receipt records the
change and replay of later turns still uses their recorded reads. Prefer a
workflow for corrections that are part of the domain.

## Outlets and receiver deduplication

An outlet is how a context reaches another system. The effect
`workflow.publish(outlet, command)` commits with its turn.
`runtime.connect(store, outlet, receiver)` binds the receiver, and must be
called before the worker starts.

The worker calls `receiver(id, command, now)` outside any transaction, then
records the delivery. `now` is the database time at which the worker found
the item still pending and due. `id` is `folio:<schema>:<work item ID>`. It is stable
across retries and workers, and, because work item IDs derive from the
parent message ID, across a re-execution of the same message. The receiver:

- must deduplicate by `id`, durably and atomically with its own effect;
- must return `Ok(Nil)` only after it has durably accepted the command;
- otherwise answers with its own type, `error.Declined`, never a `Fault`:
  `Error(RetryLater(reason))` to be called again later without counting,
  or `Error(Rejected(reason))` to count toward quarantine, which the third
  rejection reaches with reason `rejected <reason>`. A retried item is
  postponed by a quarter of how late it already is, between 100 ms and
  10 s, so a receiver that stays unavailable is called less and less
  often. An exception counts toward quarantine as `callback`;
- maps a fault it gets from another system itself. A busy or unsure
  destination (`Busy`, `Uncertain`, a lost connection, a timeout) is
  `RetryLater`. A destination that refuses the command, or whose handle no
  longer matches its schema (`SchemaChanged`, which only reopening a
  matching definition clears), is `Rejected`: the item is quarantined
  after three calls and an operator resumes it once the destination is
  repaired, under the same ID. Nothing a receiver answers stops or slows
  the source worker, and the items behind a failing one keep flowing.

A receiver call is bounded at 5 s. A call still running then is killed,
the delivery is `Uncertain` and postponed, and its late answer is ignored;
killing it does not undo what it had already done elsewhere, so the next
call, under the same ID, must find it.

Expect the receiver to be called again after a crash between its
acknowledgement and Folio's commit, after a timeout, and to be called
concurrently by two workers. To reconcile duplicate calls, keep the IDs
the receiver accepted: an ID it accepted twice was acted on once if it
deduplicated, and an ID Folio still lists as pending or quarantined was
not acknowledged, whatever the receiver did. If the receiver is another Folio context, submit with `id` as the
message ID; its receipts then deduplicate, as in
[`examples/src/handoff.gleam`](examples/src/handoff.gleam).

## Retention and erasure

Receipts (`folio_journal`) keep the command, the outcome and a JSON trace of
every read and write, so they copy domain data, including sensitive values.
A turn refused by a broken reference or an invariant also keeps the answer,
writes and effects it proposed, as replay evidence, so a breach trace holds
the rejected payload. It has the same access as the rest of the trace and
is pruned with it.

`runtime.prune_traces(store, older_than_ms, limit)` replaces up to `limit`
(1 to 1,000) traces recorded more than `older_than_ms` ago, by database
time, with `null`, and returns how many it changed. Call it repeatedly until
it returns 0. After pruning, `replay` returns `TraceExpired`, and a
resubmitted ID still returns its recorded outcome
(`examples/src/recovery.gleam`).

Pruning does not erase:

- the receipt's ID, instance key, destination, command payload, time,
  outcome and answer or refusal payload;
- `folio_instances`, whose keys encode domain keys;
- queued commands in `folio_pending`;
- domain rows, which only your workflows can change;
- backups, WAL archives and server logs.

Folio has no API to delete receipts or instance rows; both grow without
bound. Deleting receipts by hand shortens the deduplication window: a
retried ID would be decided again. PostgreSQL refuses to delete the receipt
of an instance's latest turn, which the instance row names. Design erasure into the domain, for
example by keeping personal data in rows a workflow can remove and out of
message IDs, keys and commands, and plan access to the journal like access
to the data itself.

## Backup and restore with pending work

All of a context's state is in its schema: domain rows, receipts, pending
work and the resource history. A dump of the schema taken in one snapshot,
such as `pg_dump -Fc -n <schema>`, restores to a consistent point. The gate
dumps the `recovery` schema with a pending deadline, restores it into
another database, opens it with a newer release whose command codec was
upgraded, delivers the deadline, replays the old receipt and prunes traces
(`examples/src/recovery.gleam` with the `pg_dump` and `pg_restore` steps in
`scripts/check`).

After a restore:

- Restore the roles and grants the schema expects.
- Open with a release whose definition the restored history includes. If
  the restored history is older than the release, migrate first.
- Work whose due time passed during the outage is due at once. Due times
  are database time: restoring to a server whose clock differs moves every
  deadline by the difference.
- Everything after the backup is gone, including receipts. Retried IDs from
  that period are decided again, on the restored facts. Outlet deliveries
  from that period may run again; if the same message is decided the same
  way, the receiver sees the same IDs and can deduplicate them. Keep
  receivers' deduplication records longer than your restore window.

## Version evolution

A mapped table's codec formats are part of its shape, and changing one is
refused at `migrate` and `open`. The formats of a workflow's key, command,
answer and refusal are recorded with the revision: changing one is refused at
the same revision and accepted at a new one. What the new code then finds
depends on what changed (`examples/src/formats.gleam`):

| Changed | An old ID, submitted again | Work already pending |
| --- | --- | --- |
| Command, wrapped by `codec.initial` from the start, then `codec.upgrade` | its old outcome | delivered |
| Command, to a codec that converts or does not read the old text | `ReusedId` | `Corrupt`, counted, paused at the third failure; listed by `unreadable` |
| Answer or refusal, which the new codec does not read | `Corrupt` | delivered |
| Answer or refusal, which the new codec reads as something else | a wrong answer, undetected | delivered |
| Key | `ReusedId` | delivered, but to another instance: the old timer is neither replaced nor cancelled |

`audit` returns the old receipts in every case. For a command that was never
wrapped, write a `codec.custom` whose type remembers which form it read and
writes that form back. Plan for change when you write the first version:

1. Wrap a command codec that may change in `codec.initial(family, codec)`
   from the start. Its format is fixed by the family and the first codec.
2. When the command changes, replace it with
   `codec.upgrade(family, old, next)`. The recorded format is the same, so
   `open` accepts it at the same revision. The command type becomes
   `codec.Revision(old, new)`: old queued commands and receipts decode as
   `Previous(_)`, new ones are `Current(_)`.
3. Deploy the upgraded decoder to every instance before any instance
   produces `Current` commands.
4. A resubmission of an old ID must send `Previous` with the original value,
   or it is `ReusedId`.

`examples/src/recovery.gleam` writes a version-one deadline, restores it
under the upgraded codec and delivers it. Only one upgrade step can be
expressed; a third revision has no supported path yet. Answer, refusal and
keyed-table value codecs can use the same two functions, but no test
exercises that.

Tables and workflows evolve by addition: add a new table or address under a
new name and migrate. Changing an installed table's columns is not
supported, and Folio provides no data migration between tables.

## On SchemaChanged

`SchemaChanged` carries no detail. Find the cause from where it appeared:

| Where | Likely cause | Action |
| --- | --- | --- |
| `open`, on a new schema | Not migrated | Run `migrate` with this definition as the owner. |
| `open` after a release change | The definition declares a table the installation lacks, or a later revision | Run the release's migration. |
| `open` or `migrate` | The database is at a later revision, or a newer Folio's engine is installed | Deploy the newer release, or run its down first. |
| `open` or `migrate` | A mapped table is recorded with another shape: a codec format, column list or parent changed | Restore the original declaration, or use a new name for the new shape. |
| `open` or `migrate` | A workflow's key, command, answer or refusal format changed at the same revision (compare `folio_formats`) | Restore the format, or raise `context.revision` and release it. |
| `open` or `migrate` | Catalog drift: a changed column, constraint, unique index, persistence, row-level security, or a function or operator in the schema | Compare with the generated tables ([DESIGN.md](DESIGN.md#migration-and-deployment)) and undo the manual change. |
| Any call on a running handle | A release raised the revision, a newer engine was migrated, or the schema was dropped | Stop this instance and deploy the release that matches the database. Refused submissions left their IDs unused; resubmit them there. The worker reports `Unavailable(SchemaChanged)` and backs off. |
