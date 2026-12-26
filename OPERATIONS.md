# Operating Shire on PostgreSQL

[Shire](README.md) · [Architecture](DESIGN.md) · [Application releases](STORAGE.md#a-new-release) · [Pilot](pilot/README.md)

The application owns its pool, supervision tree, migrations and repair
commands. Shire stores durable work alongside the application tables in
one schema per context. This guide uses `loans` for the schema name.
The [release checklist](RELEASE.md) distinguishes local tests from
deployment evidence.

| Task | Read in order |
| --- | --- |
| Start a service | [Install](#install) → [roles](#database-roles) → [pool and supervision](#starting-the-application) |
| Deploy a change | [Releases](#releases) → [compare](#comparing-code-with-a-database) → [rehearse](#rehearsing-a-release-in-ci) |
| Investigate latency | [Monitoring](#monitoring) → [pool pressure](#pool-size-and-busy) → [conflicts](#conflicts-between-turns-that-share-nothing) |
| Resolve missing work | [Quarantine](#quarantine-and-repair) → [links](#links) → [unanswered requests](#requests-without-an-answer) |
| Recover data | [Backups](#backup-and-restore) → [recovery checklist](#recovery-checklist) → [repeat erasures](#after-a-restore-and-in-a-copy) |
| Run a separate copy | [Detach before sending](#a-copy-beside-the-original) |

## Install

The application carries its migration files in `priv/migrations`. The schema's
owner applies them, for example with Cigogne:

```sh
gleam run -m cigogne all
```

The first file, `shire_loans_1`, creates the schema, Shire's eight tables and two
views. The next, `release_loans_1`, creates the application's tables. Then
[grant the application role](#database-roles) its rights and start the
application. `runtime.open` checks the runtime schema and expected
revision without running DDL. It can **write metadata**. The first successful
open establishes the deployment ID and records the declared formats.
Keep a record of the deployment ID outside the backup. Take the first
operational backup after opening the store.

Cigogne records what it applied in `public._migrations`, one table for all
contexts of the database. The packaged [pilot](pilot/README.md) applies its
files through Cigogne's library, without a Gleam project around it.

## Releases

A release either only **adds** (a workflow, an index, a table that old code
does not need), or **raises the revision**, because old code must not write
beside the new. In CI, `gleam run -m shire/migration -- check` fails for a
migration file that does neither
([STORAGE.md](STORAGE.md#checking-every-file)).

### A release that only adds

1. [Compare](#comparing-code-with-a-database) the new code with the production
   database, and **stop the release if it finds a difference**. It is the only
   step that finds a rule or a format that changed without its number. Without it
   old and new code write by different rules side by side.
2. Apply its migration, which says in its first line [why old code may go on
   beside it](STORAGE.md#a-file-beside-running-code), and grant the application
   role access to new tables.
3. Replace the nodes. Old and new serve side by side.

A missing migration is not found by `open` but by the first turn that needs
the table: `Storage("42P01")`. Work for a workflow that only the new release
knows waits in the queue, counted by `backlog`, until a new node takes it. To
go back, deploy the older release; it opens as before. Before you remove a
workflow or an outlet, let its pending work run out, because nothing takes it
afterwards. `runtime.queues` shows what is left as `Unserved(name)`. A new
subscriber needs only its link. The first event or linked outlet of a context needs
the grants on `shire_links`.
`examples/src/deployment.gleam` runs these cases.

### A release that raises the revision

1. [Compare](#comparing-code-with-a-database) the new code with the
   production database. Before the release it answers `Revision`, and lists the
   pending work that the new code cannot read. **Any other difference stops the
   release.**
2. Apply the file: `gleam run -m cigogne up`, one release at a time. From its
   commit every old node is refused.
3. Grant access to new tables, start the new nodes and stop the old ones.
4. Compare again, for work that the old nodes queued meanwhile.

**Service pauses from step 2 until the new nodes run.** Until then every call
on an old node returns `SchemaChanged` and records nothing, so callers can send
the same IDs to the new nodes. Old workers do not stop: their polls end with
`SchemaChanged`, they try again with growing pauses up to 30 seconds, and leave
the pending work alone. A process monitor sees a healthy process, so alert on
that ending of a `Called` [event](#monitoring).

The file waits for the turns in flight, and new turns wait behind it; callers
may get `Busy` meanwhile. If it cannot get a lock in 2 seconds, or a statement
takes 4, it fails whole and changes nothing. Apply it again. Do not remove the
two limits: without them a file can hold up every turn after Cigogne itself has
given up.

**To go back**, compare the old code with the database, run
`gleam run -m cigogne down`, and deploy the old release. Run the down from the
newer release's folder or package: the older one lacks the file, and Cigogne
refuses. The down undoes the file with the newest stamp. Shire's first file
refuses its own down while there are receipts, pending work or subscriptions.

Deploying only the old code changes nothing: it is refused until the down ran.
For a file [beside running code](STORAGE.md#a-file-beside-running-code) the
order is the other way round. Deploy the old code first, then undo the file,
or the new code fails at the first turn that needs what the file made.

**An interrupted release leaves the old one serving.** A file that fails, or
whose program is killed, changes nothing, and once repaired it applies.

`examples/src/upgrade_safety.gleam` and `examples/src/release_fence.gleam` run
releases up and down beside open nodes.

### Comparing code with a database

`runtime.compare(definition, pool, turns: 1000)` asks a definition whether it
can take over from the code that serves the database now. Make it a command of
your application that fails on a difference, as the [pilot's](pilot/README.md)
`compare` does, and have every release run it first. It only reads, works
at any revision, and needs no right that the application's role lacks.

| Difference | Meaning | Action |
| --- | --- | --- |
| `Tables` | Shire's tables are missing, of another Shire, or altered | [On SchemaChanged](#on-schemachanged) |
| `Revision(database:)` | The database is at another revision. Expected before a release and before its down | Any other time, apply the release or deploy the matching code |
| `Formats(workflow:)` | A message format changed under the same number | Raise the revision, or restore the format |
| `Unread(id:, workflow:)` | Pending work that this code cannot take | Restore the format or the workflow, or let the work run out first |
| `Turn(id:, workflow:, replay:)` | A recorded turn comes to another result (`Diverged`), or this code cannot read all of its record (`InsufficientEvidence`). Only the latest of each workflow is named | Raise [the revision or the rules' number](STORAGE.md#when-only-a-rule-changes), or restore the rule or the format. If neither changed, the row is damaged |

`decided` says how many of the latest `turns` receipts were decided again. A
receipt counts only if its port is `recorded`, its trace was not pruned, and it
ran at the definition's own revision and rules. **With `decided: 0` nothing is
known about the rules**, so print the number.

Reading the views and the latest turns, and each page of 500 pending items, has
the 10 seconds of a call; the whole has no limit. 20,000 pending items took
under 0.2 s, 500,000 took 2 s, and a lock that another session kept ended it
with `Busy`.

### Rehearsing a release in CI

The last release's code and the new one's take turns on one empty database.
Write a module that submits each of your commands once and delivers a deadline;
[`rehearsal`](pilot/test/rehearsal.gleam) is the pilot's. With `DATABASE_URL`
and the application's own settings on a disposable database:

```sh
git worktree add ../last v1.4.0                     # the release that serves now
(cd ../last && gleam run -m cigogne all)
(cd ../last && gleam run -m rehearsal first)        # served
gleam run -m shire/migration -- check
gleam run -m cigogne all                            # the new files
gleam run -- compare                                # no difference
(cd ../last && gleam run -m rehearsal second)       # served, or refused
gleam run -m rehearsal third                        # served
```

The old code must be `refused` if the release raises the revision, and `served`
if it does not. Build the last release in a folder of its own: a build links to
the migrations of its folder.

What fails, and where, with the pilot (`scripts/rehearsal`):

| Change | Stops at |
| --- | --- |
| A new column, in a file that says nothing about old code | `shire/migration -- check`: `it moves no revision` |
| A message format, without a new revision | `compare`: `Formats("manage")` |
| A rule, without a number | `compare`: `Turn(…, "manage", Diverged)` |
| A renamed column, in a file with a false reason | the old code: `Storage("42703")` |
| A required column without a default, the same way | the old code: `Storage("23502")` |
| A column with a default, the same way | nothing |

**What no step sees:**

- **A false reason, if the old code still runs.** A column with a default that
  old code never fills passes everything.
- **A `load` that changes its meaning**, such as one that counts other rows. A
  recorded turn is decided again from what the old `load` gave.
- **A `codec.custom` or `codec.map` that writes other text under its old
  `format`**, unless pending work shows it.
- **A changed link.** Its functions run in no turn, so no receipt holds their
  result.
- A workflow without a recorded port, and whatever your module does not submit.

### Copying a large table

Copying rows into a new table took 1.6 to 2.0 seconds per million on one
machine, so a large copy does not fit into a release file. With the fleet
stopped:

1. create the new table, in a file [beside running
   code](STORAGE.md#a-file-beside-running-code), so that a new installation
   gets it too;
2. copy the rows as the owner, with `psql` and no statement limit;
3. apply the release that moves the revision and drops the old table;
4. start the new nodes.

A copy beside running nodes misses what they write after it.
`scripts/migrations` copies four million rows this way, and shows that a release
with the same copy in it goes past its limit and changes nothing.

### Another version of Shire

The name of the view `shire_engine_1` holds the number of Shire's own tables, and
every transaction names it. A version of Shire with other tables has another
number, so it does not open this schema, and this version does not open its.

There is no such version yet, and no command that writes an upgrade. One will
have to come as a further migration file, because the first never changes once a
release has carried it. From the commit that renames the view every node with this
version is refused, as at a [raised
revision](#a-release-that-raises-the-revision): `examples/src/deployment.gleam`
renames it.


## Database roles

Two roles: the owner applies migrations, and the application role runs the
application. The application role needs no right to create or change tables.
For a context `casedesk` with one table, `cases`:

```sql
GRANT USAGE ON SCHEMA casedesk TO desk_app;
GRANT SELECT ON casedesk.shire_engine_1, casedesk.shire_revision_1, casedesk.shire_erased TO desk_app;
GRANT SELECT, INSERT ON casedesk.shire_journal, casedesk.shire_deployment, casedesk.shire_links TO desk_app;
GRANT SELECT, INSERT, UPDATE ON casedesk.shire_instances, casedesk.shire_formats, casedesk.shire_obligations TO desk_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON casedesk.shire_pending TO desk_app;
GRANT SELECT, INSERT, UPDATE ON casedesk.cases TO desk_app;
```

- The first five lines are the same for every context. Each is needed:
  `examples/src/deployment.gleam` takes them away one by one. Only those on
  `shire_obligations` are for contexts that return `Owe` or `Settle`.
- On your own tables grant what the ports do. A `SELECT … FOR SHARE` needs
  `UPDATE` too.
- `shire_formats` is written by the first `open` at each revision, and
  `shire_deployment` by the first `open` of all.
- The grant on a view stays when a release renames the view.
- `runtime.prune_traces` needs `UPDATE` on `shire_journal`, and
  `runtime.detach` on `shire_deployment`. `runtime.erase` needs `DELETE` on
  `shire_journal`, `shire_instances` and `shire_obligations`, and `INSERT` on
  `shire_erased`, and reads `shire_links`. `runtime.forget` needs `UPDATE` and `DELETE` on `shire_erased`.
  Run them as the owner or a maintenance role.
- `shire_links` belongs to contexts that declare [events](#subscribers), or have an
  outlet that a [link](#links) serves. With `SELECT` the application's role copies
  events and starts with its links, and with `INSERT` it makes a new one and
  imports. It cannot end a subscription. `event.unsubscribe`,
  `resubscribe`, `retarget` and `discard` need `UPDATE` there, and so does `runtime.erase` for
  a context with events. Give that to the operator's role only.

Only the application's workflows should write the tables that a decision reads.
Another program must do it in a serializable transaction. A trigger can change
rows behind a decision; Shire does not look for one.

## Starting the application

`shire` is an OTP application that Gleam starts before your `main`. In your own
tree, start the `pog` pool first and the delivery worker after it, under a
rest-for-one supervisor, so that a new pool also gets a new worker. Open the
store inside the worker's start function, so that every restart checks the
schema again. From [`pilot/src/pilot.gleam`](pilot/src/pilot.gleam):

```gleam
let worker =
  supervision.worker(fn() {
    case runtime.open(desk.definition, name) {
      Ok(store) ->
        runtime.supervised(
          runtime.observed(store, by: observer),
          duration.milliseconds(settings.poll_ms),
        ).start()
      Error(f) -> Error(actor.InitFailed(refused(f)))
    }
  })
  |> supervision.timeout(10_000)
supervisor.new(supervisor.RestForOne)
|> supervisor.restart_tolerance(intensity: 5, period: 30)
|> supervisor.add(telemetry.observer(observer, observe))
|> supervisor.add(pog.supervised(config.pool(settings, name)))
|> supervisor.add(worker)
|> supervisor.start
```

`config.pool` gives the pool its server, its user and its size
([`config.gleam`](pilot/src/pilot/config.gleam)). A host that begins with `/` is a
local socket:

```gleam
pub fn pool(settings: Settings, name: process.Name(pog.Message)) -> pog.Config {
  pog.default_config(name)
  |> pog.host(settings.host)
  |> pog.ssl(case string.starts_with(settings.host, "/") {
    True -> pog.SslDisabled
    False -> pog.SslVerified
  })
  |> pog.port(settings.port)
  |> pog.database(settings.database)
  |> pog.user(settings.user)
  |> pog.password(settings.password)
  |> pog.pool_size(settings.pool_size)
}
```

- `poll` is how often an idle worker looks for work, 1 ms to 60 seconds. Every
  outlet must be connected, or the worker does not start.
- **A sender need not wait for its listeners.** `runtime.open` needs the
  database, and a program that opens the stores of its [links](#links) so does
  not start while one of them is away or a release ahead. Give the other side
  of a link as `runtime.unopened(definition, pool)`. It is checked by the first
  call that needs it. Until that succeeds its items wait, and
  [`runtime.queues`](#monitoring) says why.
- Run one worker per context and VM. Several workers on one schema race safely.
- On shutdown a worker finishes the deliveries in flight, for at most 8 seconds,
  and ends what is left then. Everything else stays pending.
- `runtime.start(store, poll:)` and `runtime.stop` are the short form for a
  single context.
- [The observer](#monitoring) comes first, so that it hears of the worker's
  start. It takes events of any number of stores.

A pool that another application of the node starts may come before `shire`.
`runtime.open` refuses it with a fault that says so, because its
[integers are not checked](STORAGE.md#integers): start it after `shire`.

### A pool that only turns can write through

A port asks its queries through a handle, but a query function gets the raw
connection. One that commits there and writes again leaves a row without a turn.
A pool whose sessions are read-only by default closes that gap. Start it with
`pog.connection_parameter(config, "default_transaction_read_only", "on")`.

Shire's own transactions say `READ WRITE`, so `open`, turns, the worker, `resume`
and `prune_traces` work as before. Every other write on that pool fails with
SQLSTATE 25006.

It costs the application a second pool for its own writes outside a turn, with
that pool's connections, and every query must go to the right one. A query
function can still say `BEGIN READ WRITE`: the pool guards against a
mistake, not against intent.

**A read-only default does not stop Shire's turns.** Whoever sets
`default_transaction_read_only` on a role or database to freeze writes must stop
the application, or revoke its rights.

## Pool size and `Busy`

On one VM Shire runs at most 16 transactions at a time per context and pool,
or as many as [you allow](#more-or-fewer-places). It starts at eight, and gets fewer
only while more than a third of the attempts are lost to conflicts. A pool larger than 16 helps if several contexts share it,
or if the application asks its own queries on it.

A delivery worker delivers up to 16 items side by side, one per workflow
instance, and takes the next as soon as some are done. For a receiver written by
hand it is one for each [name](#outlets) that `runtime.connect` gives. It has [a
loop with its own
pages](DESIGN.md#the-worker) for the context's own work, for each outlet, and
for each context that may owe it a reply. All of them compete with callers for
the same 16 places and for the pool. On a filled database that costs callers
little: while 6,000 items were due at once, another caller's p95 was 4.2 ms. [A
pool of its own](#a-pool-for-the-worker-or-an-import) takes most of that away
too.

A call answers within 10 seconds, whatever it waits for: other turns, a place, a
connection, a lock, conflicts or COMMIT. Until then the store tries again by
itself, so do not wrap a call in a loop for `Busy`. If the caller's own caller
waits less, say so with `runtime.within(store, limit)`. It costs nothing, so a
handler can give each call what is left of its request. With
`examples/src/patience.gleam` every stage kept a limit of 1,000 ms within 5 ms.
Only a port that computes without a query is not interrupted.

- `Busy` means that nothing was committed. The time is used up, or 256 callers
  already wait for one instance or context. The worker is not one of them. The
  event of the call says where the time went.
- `Uncertain` means that COMMIT got no answer in time. Send the same ID and
  command again to learn the outcome. If the first COMMIT is still at work, the
  answer is `Busy`; ask again.

**Connections to plan for.** For each node:

| Pool | Connections in use at most |
| --- | --- |
| The sender's own | 16 for each context that uses it, whatever the number of outlets. A delivery holds none while its receiver is at work. |
| A listener's | 16 for each context on it: deliveries over the link and the listener's own turns together |

So a sender with five listeners on pools of their own can use 6 × 16. Smaller
pools work too: calls then wait for a connection. A pool opens all its
connections when it starts, so `max_connections` must hold the sizes of all
pools of all nodes.

**Give your own queries a pool of their own, or make this one larger than 16.**
Slow turns can hold every connection of a smaller pool for as long as there is
work. A turn asks again until its limit. A query of your own does not: the driver
turns it away with `ConnectionUnavailable`.

**Keep the store where a read does not copy it**: open it once, and hold it in
`persistent_term` or in the state of processes that live long. A store is a
large value, with every workflow of its context. If each request starts a process
with a function that holds the store, the VM copies all of it each time.

**Give each listener a pool of its own.** Otherwise a slow one takes the
connections of the others: its turns hold up to 16 of them for as long as they
take. If several must share a pool, make it 16 for each.

With many outlets behind at once, a caller of the sender waits behind more
deliveries for a place: while both wait, every second place goes to a delivery.
Give the worker [a pool of its own](#a-pool-for-the-worker-or-an-import) then.
More than 256 waiting deliveries of one context and pool are postponed, and 16
outlets with full pages come near that.

Without a limit, a call was measured at 28 seconds until its `Busy`.
A shorter limit makes `Busy` more frequent under load, and `Uncertain` if COMMIT
is slow.

A worker does not use this limit. It postpones an item after ten attempts that
met contention, five if they waited for a lock, or when none could begin within
5 seconds. Other instances go on
meanwhile, as long as one of the loop's 16 lanes is free. With one item in the
way, unrelated items of that loop came late by, in ms:

| In the way | p95 | Most |
| --- | ---: | ---: |
| A lock held on its row | 23 | 26 |
| A conflict in every attempt | 25 | 29 |
| Attempts of 1 s that end in a conflict | 24 | 26 |
| Attempts of 4 s, of which the first ends in a conflict | 24 | 38 |

(`examples/src/blocked_page.gleam`, one item due every 50 ms and a poll of 20 ms;
[what was run](RESULTS.md#beside-one-slow-item).) 16 slow instances at once still
hold up the rest, and later items of the same instance wait for the slow one.
Items of others that are due after those wait only until the worker has looked
through them: 0.1 s behind 1,000 ([measured](RESULTS.md#behind-the-backlog-of-one-instance)).
What is queued behind an item [does not delay it](DESIGN.md#the-worker).
While that instance is busy, this costs a query for every 16 of its items in each
`poll`. With long backlogs keep `poll` at 100 ms or more.
Keep turns short, or give slow workflows a context of their own.

After a restart of PostgreSQL expect several seconds of `Busy`, until the driver
has connected again. The driver keeps the closed connections in its pool. Shire
throws them away as its calls meet them, and so clears the pool for your own
queries too. **A pool that Shire does not use keeps them while it is busy**, and
each query that gets one fails, with pgo 0.20: use the pool that you gave Shire,
or start your own again after a restart.

### More or fewer places

`runtime.places(store, at_most: 32)` lets the context have 32 transactions at once
on this pool instead of 16. It helps if turns mostly wait, for a slow COMMIT or a
network, and hardly meet each other's rows. Commands a second of 64 callers on a
pool of 64 connections ([what was run](RESULTS.md#more-places-for-a-context)):

| Places | A COMMIT of 1.8 ms | A COMMIT of 5.8 ms |
| ---: | ---: | ---: |
| 16 | 4,221 | 2,083 |
| 32 | 5,072 | 3,254 |
| 64 | 4,980 | 3,275 |

- **Give the pool as many connections**, and count them for every node. Read 16 as
  your number wherever this guide plans connections.
- **Do it only if `spent.place` is long** in the [events](#events) while
  `conflicts` are few. A context that loses a third of its attempts narrows
  whatever you allow.
- **Give the same number to every store of the context on the pool**, the one in
  the worker's start function too. Otherwise the smaller one narrows the others.
- A smaller number leaves connections to other contexts on a shared pool.

### When a host vanishes

A host that loses its power or its network closes no connection. If it was in a
turn, PostgreSQL still holds the locks of that turn: on the rows it wrote, and
on the names that a release changes. Until they are free, calls for the same
instance wait or answer `Busy`, and a release fails on its `lock_timeout` and has
to be applied again. Calls that touch none of those rows go on.

Shire limits this in each of its own transactions, and needs no setting for it:

| Lost | The locks are free |
| --- | --- |
| between two statements, or before COMMIT | when the session was silent for the rest of its attempt, a tenth more and 0.1 s: at most 5.6 s |
| while a statement runs | when the statement ends, at most 4.5 s, and then at most 5.6 s of silence |
| during COMMIT | when COMMIT has gone through or was refused. It asks nothing of the host |
| while PostgreSQL sends a large answer | **only when TCP gives the host up** |

COMMIT has no limit of its own, with or without a host. Shire's part of it, the
check that a claim has its receipt, is one lookup and waits for nobody. What
takes longer is yours: a deferred trigger, or a synchronous standby that does
not answer.

In the last case PostgreSQL waits for the host to take the answer, and none of
its limits applies to that wait, `transaction_timeout` of PostgreSQL 17
included. It needs an answer that is larger than what the system buffers for a
connection, so let a port read few rows. `pg_stat_activity` shows such a session
as `active` with the wait event `ClientWrite`, and `pg_terminate_backend` ends
it at once. `tcp_user_timeout` on the server does so by itself. Tried once
between two containers, a client was cut off while a large answer came: with a
setting of 10 s its session and locks were gone after 12 s, and without one they
were still there after 40 s. Choose it longer than the interruptions that your
network has and gets over, for example 30 s.

Three settings of the server are still worth having:

- `idle_in_transaction_session_timeout`, for the application's own transactions.
  Shire does not see them, and they can hold the same rows. Inside its own
  transactions Shire's value counts, also where yours is shorter.
- `tcp_keepalives_idle`, `tcp_keepalives_interval` and `tcp_keepalives_count`. A
  lost host's sessions stay open after their locks are gone, and count towards
  `max_connections`. By default Linux looks for a silent host only after two
  hours.
- `tcp_user_timeout`, as above.

A host that vanishes while it applies a migration holds the name that every
turn reads. The files of `shire/migration` have PostgreSQL end such a session
after 4 s of silence, and nothing of the file is applied.

`examples/src/adversity_vanished.gleam` holds the first three rows of the table
in the gate, and the migration, with a host that was stopped.

### The driver's queue, locks and slow turns

Keep the pool's `queue_target` and `queue_interval` at the driver's defaults.
They decide when the pool turns a caller away, and Shire asks again until its
limit.

A turn may wait 750 ms for a lock before it starts again, and one attempt may
take 5 seconds. A turn that takes longer ends with `Storage("57014")`, which a
worker counts as a failure.

[DESIGN.md](DESIGN.md#what-a-caller-does-with-each-result) lists what a caller
does with every other result.

### A pool for the worker or an import

Places belong to a context *and a pool*. So a store that is opened on a second
pool has its own places, its own adaptation to conflicts and its own
connections. A flood through one cannot take a place from calls through the
other. It needs no setting: start a second `pog` pool, and give its name to
`runtime.open` in the worker's start function, or in the import.
`examples/src/own_pool.gleam` checks it in the gate.

Do it when callers must stay fast beside a backlog, a bulk import or any flood
that meets many conflicts. Measured side by side, in ms
([what was run](RESULTS.md#beside-a-flood)):

| In the way | The other caller's p95, one pool | Two pools |
| --- | ---: | ---: |
| 6,000 due items, filled database | 3.3 | 1.7 |
| 6,000 due items, new database | 7.8 | 3.4 |
| 2,500 commands a second that conflicted on one page | 43.5 | 4.2 |

What it costs:

- **Connections.** Four were enough for a worker. They count towards
  PostgreSQL's `max_connections`.
- **Perhaps somewhat fewer deliveries.** The median was between 3% less and 3%
  more, which is within what the runs differ by; on a busy machine it was up to
  17% less.
- **The queue of an instance is per pool as well.** Turns of one instance that
  come through both pools no longer wait in the VM. They meet in PostgreSQL,
  where one of them conflicts and runs again. With callers and deliveries all
  on *one* account, 21% of the callers' attempts were lost, against none on one
  pool. Their p95 rose from 1.4 ms to 238. Keep one pool if callers and the
  worker mostly use the same instances.

A second pool does not make the flood itself faster, and does not help when
PostgreSQL or the machine has no capacity left. Nor does it keep a call from
conflicts of its own: in the last row the caller read the page that the flood
wrote to, so 17% of its attempts were lost and ran again. Shire's journal has
[a key](DESIGN.md#shires-tables) that spreads the rows. A table of the application
can still have such a page.

### Conflicts between turns that share nothing

PostgreSQL tracks an index lookup by page. Two turns that each look a row up
and add one on the same page conflict, although their rows differ. Each lost
attempt is work done twice. If more than a third are lost, the context also gets
fewer places, and all its callers wait while PostgreSQL is nearly idle.

In the [events](#events) it is this pattern, over many calls:

- `conflicts.serialization` is above 0 in several percent of the calls, on
  instances and rows that have nothing in common;
- if it is a third or more, `spent.place` holds most of the time, also in calls
  without a conflict;
- `spent.running` and `spent.commit` stay as they are on a quiet day.

If the commands do write the same row, the conflicts are real: the narrowing is
right, and the cure is in the model. If they do not, look for a table where
many commands create rows whose
[keys sort by arrival](STORAGE.md#keys-of-rows-that-many-commands-create).
A new database has such conflicts until its tables outgrow a few pages. Message
IDs may sort as they like: the journal's key
[scatters them](DESIGN.md#shires-tables).

## Monitoring

| Signal | Source | Watch for |
| --- | --- | --- |
| Backlog | `runtime.backlog(store)`: `pending` (all, including future and paused), `due` (can be delivered now), `paused`, `oldest_due` | `now - oldest_due` growing: delivery falls behind. `paused > 0`: see [quarantine](#quarantine-and-repair). |
| The listener that is behind | `runtime.queues(store)`: for the context's own work, each outlet, each event to copy, each [subscriber](#subscribers), each reply not fetched, and each queue that this process does not serve (`Unserved`): `pending`, `late`, `paused`, `following`, `oldest`, `untaken`, and the `reason` that the oldest waits for | `now - oldest` or `late` of one queue growing. The reason `schema changed` or `standby` for longer than a release or a failover takes. Any `Unserved` that no newer node serves. The reason `waits for work:…`: see [below](#an-item-that-waits-for-another). |
| A subscriber that nobody serves | `event.overview(store)`: `queued.untaken`, since when the next copy has been there to take | `now - untaken` over a time of your choice: see [subscribers](#subscribers). |
| Quarantine | `runtime.quarantined(store, limit)`: ID, workflow, due time, failures and reason, no payload | Any entry. |
| Calls | `Called` [events](#events): how each call ended, its attempts and conflicts, and where its time went | A steady rate of `Busy`, `Uncertain` or `Failed`. `Upkeep` that does not end with `Done`: the worker cannot poll. `Deliver` that fails again for one `work`. `Deliver` that ends `Refused` more often than you expect: see [below](#deliveries-that-were-refused). |
| Lateness | `late` of a `Deliver`: from the due time to the start of its last transaction. For an outlet that includes the receiver's call. | A steady rise. |
| An event that nobody hears | `Unheard` | Any, if somebody should listen. An import brings such events later. |
| Worker | `WorkerStarted`, `PageLost`, `Quarantined`, `Dropped(n)` | Starts that repeat. Any `Quarantined`. `Dropped`: the observer was too slow, or not running, and `n` events are lost. |
| One delivered item | `runtime.audit_delivery(store, id)`, with the ID from an event or the quarantine | Its command, time and outcome. Sensitive data. |
| Clock | `runtime.now(store)` | A jump against the clock of the hosts. |

### Events

`runtime.observed(store, by: name)` sends an event for each call to the
`telemetry.observer` of that name, a process under your supervisor. It handles
one event at a time. An exception in the handler is ignored, and a slow one
loses events, never turns or deliveries: over 1,000 waiting events the next ones
are dropped and counted.

Shire brings no metrics library. The handler hands an event to yours. From
[`examples/src/measures.gleam`](examples/src/measures.gleam), where `execute`
stands for a function such as Erlang's `telemetry:execute/3`:

```gleam
telemetry.Called(context:, call:, ending:, attempts:, spent:, ..) -> {
  let #(kind, workflow) = case call {
    telemetry.Submit(workflow) -> #("submit", workflow)
    telemetry.Deliver(workflow, ..) -> #("deliver", workflow)
    telemetry.Read -> #("read", "")
    telemetry.Upkeep -> #("upkeep", "")
  }
  execute(
    "shire.call",
    [
      #("attempts", attempts),
      #("queued_us", spent.instance + spent.place + spent.connection),
      #("running_us", spent.running),
      #("commit_us", spent.commit),
    ],
    [
      #("context", context),
      #("call", kind),
      #("workflow", workflow),
      #("ending", string.inspect(ending)),
    ],
  )
}
```

- **`work` is for logs only.** It is another value for each item, so as a label
  it would make a series for each. Everything else has few values: the names in
  your code, SQLSTATEs and the names of constraints.
- **No event holds a command, an answer, a message ID, an instance key, or text
  of a port or a receiver.** `Failed("port")` and `Failed("retry later")` say
  only that much. A caller has the whole `Fault`; for a worker's item the
  [reason](#quarantine-and-repair) is in `runtime.quarantined` once it was
  counted. While an item waits, its
  latest reason is in the column `reason` of `shire_pending`, and `queues` gives
  that of the oldest.
- **`RefusedBy(constraint)` asks for a look at the code.** The caller was refused,
  and correctly. But the constraint saw what the port had not loaded, so the
  refusal may give wrong numbers.
- `Failed("obsolete")` of a delivery needs no action: the item was replaced or
  cancelled after the worker had read it.
- An idle worker reports each poll as an `Upkeep`. Leave them out of a log.
- Over a link the other context's turns are calls of the store given as `to:`.
  Observe that store too, to see what fails there.

## Running a repair

`queues`, `quarantined`, `resume`, `resume_all`, `send_again`, `erase`,
`forget`, `prune_traces`, `settlement` and `detach` are functions, and need the
application's definition. Give each one that you use a command in the
application's own program. Such a command opens a pool and a store, makes the
call, prints what it returned and ends. It may run beside the workers, on any
host that reaches the database; a worker finds what it changed at its next poll.

The [pilot](pilot/README.md) has `inspect`, `resume`, `resume-all` and `erase`
to copy, each a few lines in `pilot/src/pilot.gleam`. Run `detach` before starting workers on a copy.
During recovery, hold workers until [reconciliation](#recovery-checklist). `send_again` needs a store with the outlet's `link` or
`connect`, and some calls need [more rights](#database-roles) than the
application's role has.

## Quarantine and repair

A worker postpones an item that met a passing problem and does not count it:
`Busy`, `Uncertain`, `Standby`, a database short of resources (SQLSTATE class
53), or a receiver that answered `RetryLater` or did not answer in its time. A
[link](#links) answers so while the other context is busy, on a standby or being
released. The pause is a quarter of the item's lateness, between 100 ms and 10 seconds. While an item
waits, later items of the same workflow instance can overtake it; in loaded runs
20 to 39 did. Only messages of a rule that [asked for an
order](STORAGE.md#messages-that-keep-their-order) cannot.

Every other failure is counted. The item is tried again after 100 ms and after
200 ms, and the third failure pauses it with a reason. The reason begins with
the word that the item's [events](#events) have in `Failed`, and goes on with
what Shire knows:

| Reason | Cause |
| --- | --- |
| `corrupt <what>` | Stored text that the code cannot read: `corrupt command of order`, `corrupt refusal of order`, or a row, `corrupt sql row`. `corrupt port` is a row that a port refused with `port.unexpected`. |
| `raised` | An exception in a codec, key function, rule, port or receiver. |
| `died` | The process of the delivery ended while such code ran: a process that the code had linked itself to failed, or somebody killed it. The crash report of that process is in the log. Start it unlinked, or under a supervisor. |
| `did not return` | Such code was still running 13 seconds after the delivery began, and was ended. The delivery is not recorded. Look for a wait or a loop without an end. A receiver is not meant here: its call is ended after 5 seconds, as [`unanswered`](#outlets). |
| `port <what>` | A port's query returned an unexpected number of rows (`port wrote 1 rows, expected 2`) or an integer out of range, or the port broke its transaction. |
| `storage <code>` | PostgreSQL refused: a missing right (`42501`), a missing table (`42P01`), a statement over its limit (`57014`). |
| `constraint <name>` | A write broke this constraint of your tables. `constraint` alone: a trigger raised something else as the name. |
| `invalid <what>` | A value that cannot be written: `invalid answer of order`, `invalid key of order`, `invalid due time of deadline approval of order`. `invalid settlement of order`: a `Settle` where nothing was owed. |
| `duplicate deadline <name>` | One turn armed or disarmed this deadline twice. |
| `mismatch <what>` | The work names something this definition does not have: `mismatch deadline approval of order`. |
| `unbound <name>` | An outlet with no receiver. |
| `internal <what>` | Shire could not complete the delivery for a reason of its own, which the text says. |
| `reused id` | Another message has a receipt under this ID. This can happen when the turn that queued the item was [forgotten](#retention-and-erasure) and ran again. Delete the item's row as the owner and send the message under a new ID. Or erase and forget the item's own receipt too and `resume` it: the receiver is then called a second time under the same ID, and may take that for a repeat. Over a [link](#links) only the new ID helps: the other context knows a message by its text here, and answers `rejected reused id` for as long as it has a receipt with the ID. |
| `rejected <text>` | An outlet's receiver answered `Rejected`, with the first 200 characters of its reason, a NUL written as `\0`. Or the other context of a [link](#links) met a lasting fault, whose reason from this table follows: `rejected storage 42501`. `rejected erased`: see [below](#what-waits-and-what-was-not-read). On `shire_reply:…`: the context that asked could not take [the reply](#replies-that-were-owed). |
| `erased` | The item's turn was decided before and [erased](#retention-and-erasure). It was queued a second time, after `runtime.forget` had let the turn that queues it run again. |
| `chain of more than 100 turns` | So many turns led to the item, one after the other, without a wait. It was paused before its first try: see [below](#a-chain-without-an-end). |
| `copied` | The item waited in an outlet, or for a workflow that the definition in use did not have, when this database was [detached](#a-copy-beside-the-original) from its original, which sends it. |

A reason holds the names of your code and tables, SQLSTATEs and numbers of rows,
and no value of a command, a row or an answer. The one exception is the text of
a receiver of your own: write no data of a person into `Rejected` or
`RetryLater`.

A paused item blocks nothing else, except the messages that [follow
it](#an-item-that-waits-for-another). To repair it:

1. List the items: `runtime.quarantined(store, 100)`.
2. Find the cause. The command is in the column `command` of
   `shire_pending`; it can be sensitive.
3. Repair the data, deploy a corrected release, or connect the outlet.
4. `runtime.resume(store, id)`. The item is due at once, with its failures
   cleared. It returns `Obsolete` if the item is not paused any more.
5. If one cause has paused many, `runtime.resume_all(store, reason)` resumes all
   that have exactly this reason, as `quarantined` gives it, and returns how
   many. It goes once through the queue, 500 items in a transaction, beside
   workers and callers. It may be stopped and run again. An item whose cause is
   still there is paused again at its third failure. Do not use it for `copied`:
   the original [sends those](#a-copy-beside-the-original).

A turn that arms the same deadline again replaces a paused item, and
`disarm` deletes it. There is no call to discard an item that can never be
read; delete its row from `shire_pending` as the owner. What followed it then goes
at once.

A repair with SQL leaves no receipt. Prefer a workflow for corrections that
belong to the domain.

### An item that waits for another

A rule can ask that its messages [keep their
order](STORAGE.md#messages-that-keep-their-order). Then each waits until the one
before it is gone from the queue. `runtime.queues` counts those that wait as
`following`. If the oldest of a queue is one, its `reason` is `waits for ` with the
ID of the item before it, which may be in another queue.

Look for that ID in `runtime.quarantined`. If it is paused, repair and `resume` it,
or delete its row: that is what holds back the others. If it is not, it is
postponed, and its own queue says why. This lists what waits, and for what:

```sql
SELECT p.machine, p.id, b.machine AS before_machine, b.id AS before_id,
  b.paused, b.failures, b.reason
FROM shire_pending p CROSS JOIN LATERAL (SELECT * FROM shire_pending b
  WHERE b.line = p.line AND b.place < p.place ORDER BY b.place LIMIT 1) b
ORDER BY p.due, p.line, p.place;
```

Many that wait make each poll of their queue slower: 100,000 took it 0.11 s
([RESULTS.md](RESULTS.md#an-order)).

### A chain without an end

A workflow that sends to itself, or two that send to each other, would keep the
database busy for ever. So an item to which more than 100 turns led without a wait
is paused, with the reason `chain of more than 100 turns`, and with the event
`Quarantined`, whose fault is `long chain`. Nothing is lost.

1. Look at what led there: `runtime.audit_delivery` of the items in the journal
   with the latest times, or their `machine` in `shire_journal`. The same few names
   come again and again.
2. If the chain has no end, release a rule that has one, and delete the item. A
   resumed item meets the new rule too.
3. If it was an honest one, `resume` it, or all with `resume_all` and this reason.
   It goes on for 100 turns more. Messages in an order are paused one after
   another, so they may need it more than once. Then
   [let it wait](STORAGE.md#a-chain-of-many-turns) at each step.

A chain that arms a deadline a moment ahead at each step is never paused. If it
runs wild, it shows as calls that do not end: a steady rate of `Deliver` for one
workflow without a `Submit`.

### Deliveries that were refused

A receiver may refuse a message. That is an outcome: the item is done, nothing is
paused, and for a late deadline it is quite normal. **The sender's receipt says
so**, for a message of the same context, over a link, and for the copy of an event.
This counts them, by workflow, outlet and subscriber:

```sql
SELECT machine, count(*), max(moment) FROM shire_journal
WHERE result = 'no' AND id LIKE 'work:%' GROUP BY machine ORDER BY machine;
```

It reads the whole journal. In events it is a `Called` with the call `Deliver` and
the ending `Refused`, or `RefusedBy` for a constraint that the decision named.

- **For a message of the same context** the receipt is the receiver's own, with the
  refusal: `runtime.audit_delivery(store, id)`.
- **Over a link** it says only that it was refused. The refusal is in the journal of
  the other context, under `input:shire:<schema>:<work item>`. The answer to a
  `request` has a receipt of its own here, under the same ID with `:reply`.
- **A receiver written by hand** cannot say it. Its `Ok(Nil)` is a delivery.

## Outlets

An outlet is how a context reaches another system. The worker calls
`receiver(id, command, now)` outside any transaction and then records the
delivery. The receiver:

- **deduplicates by `id`**, durably and together with its own effect. The ID is
  `shire:<schema>:<work item>` and the same on every call. Expect a second call
  after a crash or a lost answer, and two calls at the same time;
- returns `Ok(Nil)` only after it has durably accepted the command;
- returns `Error(RetryLater(reason))` when it is busy, unsure or not reachable;
- returns `Error(Rejected(reason))` when it refuses the command, or when a
  person has to repair something first. The third rejection pauses the item.

A call may take 5 seconds, or what is left of the delivery's limit. Then it is
killed and the item is delivered again later; what the call had done elsewhere
stays done. The delivery ends with `Failed("unanswered")` in events, and
`runtime.queues` gives `unanswered` as the reason. It is never counted, so a
receiver that is always too slow is not paused: alert on the age of its queue.

**Calls run side by side only if you say what may.** `runtime.connect` takes
`one_at_a_time_by`, a function from the command to a name. A worker calls the
receiver for one item of a name at a time, and for up to 16 names at once:

| `one_at_a_time_by` gives | Then |
| --- | --- |
| the account, the customer or the order | what concerns one of them goes one after the other, and a slow call holds up only its own |
| something else for each item, such as the payment's own ID | nothing waits for another item |
| `""` for every item | one call at a time. If each takes a second, that is one item a second, and one that hangs delays all by 5 seconds at each try |

This is an order inside one worker, and no lock. The worker of another node can
call for the same name at the same moment, and so can `send_again`. A call that
was killed after its 5 seconds may still be at work over there when the next one
comes. So if two calls for one account at once do harm, the other system has to
refuse the second. An exception in the function counts as a failure of
the item, as one in a link's mapping does, and the receiver is not called.

If the receiver is another Shire context, do not write one: use a link. For
an outside service, [STORAGE.md](STORAGE.md#asking-an-outside-service) has a
receiver that also records what the service said.

To reconcile with the other system, compare the IDs it accepted with those that
Shire still lists as pending: an ID it accepted twice was acted on once if it
deduplicated.

### Links

`runtime.link(store, link, to: other)` serves an outlet from another Shire
context. The node that runs the sender's worker needs a pool on the other
context's database, and there the [rights](#database-roles) of an application role.

**An outlet keeps its first link.** The first `runtime.link` of an outlet writes to
the sender's `shire_links` where it goes and whether it wants an answer. A release
that links it to another address, or as the other of `forward` and `request`, does
not start: `Invalid` names both. The nodes of the release before go on. Give the new
address [an outlet of its own](STORAGE.md#an-outlet-to-another-address).

What the worker does with a fault of the other context:

| Fault there | The item | Because |
| --- | --- | --- |
| `Busy`, `Uncertain`, a lost connection, a database short of resources or shutting down | waits | a later try can succeed |
| `Standby`: the address leads to a server that takes no writes | waits | in a failover this lasts for seconds, until the standby is promoted or the address leads to the new server |
| `SchemaChanged` | waits | that context is being released, or this node has the old code for it. The new code clears it. |
| Any other, such as `Storage("42501")` or `ReusedId` | is paused at the third try | somebody has to repair it |

`Standby` is told by where a fault comes from, not only by its code. SQLSTATE
`0A000` or `25006` when a turn begins, or `25006` at its first write, is a
standby. The same codes from a query of a port are not: that server had already
taken a write. They are counted.

**What waits is not in the quarantine**, however long it lasts. That is so for a
receiver that stays at another release, a database that is missing or was changed
by hand (`SchemaChanged` too), and an address that stays on a standby. The
sender's work waits, with pauses of up to 10 seconds, and nothing else waits
with it. `runtime.queues` shows it: `late` and `now - oldest` of that outlet
grow, and `reason` names the fault. In events it is deliveries that end with
`Failed("retry later")` or `Failed("unanswered")` again and again for the same
`work`. Alert on the age.
`backlog` counts such an item as `due` only between its pauses, so do not take
that number for it. If the other context has been released, replace the node.

#### Replies that were owed

The reply to a `link.request` whose answer was owed waits in the queue of the
context that owed it, as `shire_reply:<context>:<deployment>:<outlet>`. The
worker of the context that asked fetches it, and polls that queue as often as
its own.

- **It waits there while the asker has no worker**, or no longer has the link. It
  counts in the `backlog` of the context that owed. In events its workflow is
  `shire_reply`, and they are events of the store given as `to:`.
- **`rejected internal nothing here asked for this reply`**: the asker's
  database does not have the request, as after the restore of an older backup.
  Let it submit the command that asked again, under the same ID. That brings the answer, and
  `resume` then clears the paused reply, which is a repeat. In events a request
  that is repeated after its settlement ends as the settlement, not as `Owed`.
- **`rejected internal the request here with this ID is not the one that this
  reply answers`**: the asker was restored to before its request, and has given the
  ID to another one since. That one is paused at the asker as `rejected reused id`,
  and the other context knows nothing of it. Delete both rows as the owner, and let
  the asker submit its request again under a new message ID.
- **`rejected reused id`**: the asker has another answer than this one, for example
  one that it was [given by hand](#requests-without-an-answer). A person has to
  decide which one holds. Then delete the row as the owner.
- **The poll costs the other context little.** With a poll of 100 ms one took
  1.3 ms, 3 ms beside 20,000 due items of its own and 11 ms beside 200,000
  (`test/return_cost.gleam`, each the median of 5 seconds of one run).
- **A context that is away holds up no other work for longer than
  [any item can](#pool-size-and-busy).** With one request held by a lock there,
  the asker's own work came at most 3.8 s late; with a held reply, or a
  database that took no connection, less than 0.1 s (`test/reply_wait.gleam`,
  one item due every 50 ms, single runs).

#### Requests without an answer

`runtime.unanswered(store, outlet)` lists the requests of an outlet that were
delivered and whose answer is not here, by the IDs of their receipts, `work:…`. On
an ordinary day these are the ones that the other context still owes. It reads all
receipts: a million took 1.5 to 3 seconds on one machine. A request that still waits
in the outlet's own queue is not in the list.

**Check both sides before removing a link or erasing a request.** The list
uses the link's first timestamp and the receipt's timestamp to classify
deliveries. A clock rollback can hide an unanswered request. A manual
delivery in the same millisecond as adoption of a request link can appear
on the list. An answer obtained by resending can leave a queued copy with
the responder. Check the responder's obligations and `Reply` queues too.
A scan reads receipts in batches, so repeat the check after traffic stops.

For any resend below, first [verify identity, route and order](#recovery-checklist).

| Why it has no answer | What to do |
| --- | --- |
| The other context still owes it | Settle it there with a turn of its instance. |
| The reply waits there, or is paused | Run a worker here that has the link, or repair the reply and `resume` it. |
| This context was restored, and had the answer before | `runtime.send_again` here. The answer comes at once. |
| The other context was restored to before the request | `runtime.send_again` here. It is decided there anew. |
| The other context has erased the request: `send_again` gives `rejected erased` | Give it an answer yourself. |
| The other context has [forgotten](#erasing-a-person) the request | `runtime.send_again` here lets it run there once more. If it must not, give it an answer yourself. |
| The other context is gone for good, or a receiver written by hand has taken its place | Give it an answer yourself. |

**To give a request its answer**, submit to the workflow that takes the answers, the
one that the link names as `reply:`. The message ID is
`shire:<this context>:<ID>:reply`, and the command is what the link would have made
of the answer that you decide on. The rule may refuse it: that is an answer too, and
the request is off the list. If the other context answers after all, the same
command is a repeat, and another one is paused there as `rejected reused id`.

Several deployments of one context may send to one receiver
([STORAGE.md](STORAGE.md#two-deployments-one-receiver)). A **copy** of a
database is the exception until you [detach it](#a-copy-beside-the-original).

### Subscribers

A subscription is a row of `shire_links` in the sender's database. The
first `runtime.link` that names a subscriber writes it, and no later start writes
there. **It ends only by hand.** STORAGE.md says how to
[add](STORAGE.md#a-listener-more) and [remove](STORAGE.md#a-listener-less) one.

`event.overview(store)` lists every event with its subscribers: the name, the
listener's address and the former ones, `since`, `ended`, whether this process has
the link, and what waits.

**A subscriber that no process serves** keeps its copies, and they add up. Shire
does not guess when that is too long. `queued.untaken` is since when the next copy has
been there to take. A worker takes it within a few polls, so warn when `now - untaken` passes a time
of your choice. An old value means one of two things:

- no process has the link. `pending` only grows. Deploy one that has it, or end the
  subscription;
- the process that has it is that far behind. Then `pending` falls.

While nothing waits there is nothing to see from the queue. Then only
`linked: False` in every process says that nobody would serve it.

| To | Call | It answers |
| --- | --- | --- |
| end a subscription | `event.unsubscribe` | `Obsolete` if it has ended |
| delete what still waits for an ended one | `event.discard` | how many. `Invalid("subscriber")` if it has not ended, and `Obsolete` if it began again meanwhile |
| begin it again, from now on | `event.resubscribe`, then `import_past` | |
| send it to another address | [`event.retarget`](STORAGE.md#a-listener-at-another-address), **before** the release with the new link | `Obsolete` if there is none of this name |
| offer a lost copy again | [Verify the original receiver](#recovery-checklist), then use `runtime.send_again` with the copy ID | |

`import_past` does not help a listener that was restored to an older backup: for
the sender these copies are delivered. Find candidate receipts in the
sender's `shire_journal` under `machine` = `<event>/<name>`. Check each
destination before resending. A retargeted subscription keeps its name.

A copy waits as an outlet's item does, and is paused and resumed like one. An
event that waits to be copied stands in the context's own work. If its copying is
paused, no listener has it. A cause is the missing `SELECT` on
`shire_links` (`storage 42501`): grant it, then `resume_all`.

## Time

Every turn is stamped with the clock of the database server, in whole
milliseconds. Shire trusts that clock. If it steps back, a later turn can record
an earlier time and deadlines come late; if it steps forward, deadlines come
early. A failover or a restore to a host with another clock does the same. Keep
the hosts' clocks synchronised, by slewing and not by stepping, and treat a
jump in `runtime.now` as an incident.

## Retention and erasure

A receipt in `shire_journal` keeps the command and the outcome. For a port that
is `recorded` its trace also keeps the state and the facts the turn loaded. All
of it can be sensitive.

`runtime.prune_traces(store, older_than:, limit:)` empties up to `limit` traces
(1 to 1,000) older than the given age and returns how many it changed. Call it
until it returns 0. A pruned turn cannot be replayed (`TraceExpired`); its ID
still answers with the recorded outcome.

Pruning removes nothing else. Shire deletes no receipt and no instance by
itself, and both tables grow. Never delete a receipt by hand: a retried ID is
then decided again.

### One receipt, by hand

The journal's key begins with a [number that follows from the
ID](DESIGN.md#shires-tables). With `id` alone PostgreSQL reads the whole table,
so name both:

```sql
SELECT id, machine, result, detail, recorded_at
FROM (VALUES ('input:order-7')) AS wanted (id) JOIN loans.shire_journal USING (id)
WHERE shard = get_byte(sha256(convert_to(id, 'UTF8')), 0);
```

`VALUES` takes any number of IDs. The ID of a submitted command stands behind
`input:`; queued work has the ID that its event names.

### Erasing a person

`runtime.erase(store, about)` removes what Shire keeps of the turns and messages
that `about` picks. `about` gets the name of a workflow, outlet or event, a command as
text, and a time; it decodes the command with the address's codec and answers
whether it concerns the person, or `Error(Nil)` if it cannot tell.
`ledger.about` in `consumers/ledger` is an example.

1. **Record the scope.** Keep an erasure list outside the database's backups.
   Include the keys that only the rows about to be deleted can tell you,
   such as order IDs.
2. **Stop new work about the person.** Pause relevant inputs, imports and
   manual resends. Keep the workers needed to settle and drain outstanding
   work. Check both sides of each link, including paused replies. Resolve
   outstanding questions while the application rows they need still exist.
3. **Delete the application's rows** through a workflow whose message ID
   does not name the person. In a context with events, delete the source
   rows before the final runtime erasure so imports cannot read them back.
4. **Erase the sender's records first.** Call `runtime.erase` and inspect
   [what waits or could not be read](#what-waits-and-what-was-not-read).
   Resolve it and repeat until `Erasure(0, [], [])`. Repeat for the other
   context. A queued message can recreate data at the receiver.
5. **Check the application tables again.** A late reply can insert a new
   application row even if the next runtime pass has nothing left to erase.
   Repeat deletion and erasure as needed. Verify both sides before resuming
   inputs. Run the list periodically and after every restore.

**Events.** `about` gets an event's name both for the event and for every copy of
it. So the erasing program needs the event, and no link. It finds a person whose
event waits, is being copied, or was copied. Beside an import the erasure waits
until the open page has been queued, and then finds it; a page that is read later
does not have the rows that you deleted. That holds only if `page` reads with the
`Db` that it is given.

Two cases Shire cannot close:

- If the application's rows are deleted after the erasure, an import knows only
  what was announced or copied before, by its digest. For a listener that never had
  the person's events it brings them. Delete the rows first.
- After `runtime.forget` nothing here knows the ID. Only your own tables, and your
  list of erasures, keep an import from bringing the person back.

Of a receipt are left the SHA-256 digest of its ID and the time it was written,
in `shire_erased`. The command, outcome, trace and instance key are gone. So are
the instance's row if its latest turn is erased, and what the turn owed, with
the answer. Whoever sends the message again hears `Erased`, whatever the
command, and nothing runs.

- **A guess confirms the digest.** Whoever has the table and can guess a message
  ID can tell that it was used. One machine computed a million such digests in
  half a second. Where that matters, use random message IDs. IDs of queued work
  are digests too.
- It is safe beside turns, workers and a second erasure. It makes a turn run
  again only if both write the same row.
- It may be interrupted: each page of receipts is erased in one transaction, and
  the next call finishes.
- It reads a page in one transaction, asks `about` outside of any, and erases in
  another. It erases a receipt only if its workflow, command and time are still
  those that it asked about, and nothing of it waits by then. If an ID was
  forgotten and used again in between, `about` is asked about what stands there
  now, so expect it to be called more than once for a page.
- It reads every receipt, in pages of 500, and ends after the last one. On one
  machine a million took 3 seconds with an `about` that compares the text, and 9 in
  a run beside other programs. One that decodes each command takes longer.
- `about` sees commands. It does not find a person whom only a message ID, an
  answer, or the trace of somebody else's turn names. Keep people out of IDs,
  and prune traces by age.
- Every turn looks for its digest, whether anything was ever erased or not. On
  one machine that took about 0.014 ms of a small turn's 0.37 ms.

`runtime.forget(store, older_than:, limit:)` deletes erased receipts of at least
that age, and only those: `older_than: duration.hours(24 * 30)` is thirty days. **A message whose ID is forgotten runs again if it is
sent again.** What it queues has the same IDs as the first time. If those still
have receipts, they count as done: a reminder with the same content does not run
again, and an outlet's receiver is not called. With other content they are
quarantined as `reused id`. To have all of it run again, erase and forget the
receipts of what the turn queued together with its own.

**A copy of an event counts as done whatever it says**, because an import may have
brought it with the row's text of a later day. So if an event's key is used again
for something else, erase and forget the first event's copies with it. An `about`
that goes by the message does, one that goes by the time may not: then no listener
hears of the new event, and nothing says so.

**Over a link, forget an ID at the sender only after the other context has
forgotten it, and never use it for another message.** A context that has erased a
message keeps only its digest and cannot tell another one from a repeat. Over
`link.forward` the new message then counts as delivered, though the other context
never took it. Over `link.request` it is paused as `rejected erased`.

Choose an age beyond every retry, restored backup and delayed message. Until then an erased receipt takes about 235 bytes with its index
entry. A million went in 2 seconds, 1,000 at a time.

### What waits, and what was not read

`waiting` lists by ID what concerns the person and is not over. Shire erases none
of it.

| It is | What to do |
| --- | --- |
| A deadline or a queued command | Let it be delivered, then erase again. |
| An item in the [quarantine](#quarantine-and-repair) | Repair and `resume` it, or delete its row from `shire_pending` as the owner. |
| A request whose answer is still owed | Settle it with a turn of its instance. |
| A `shire_reply:…` item: a reply that the asker has not taken | Let the asker's worker take it. If it belongs to the original of a [detached copy](#a-copy-beside-the-original), delete its row. |
| A request of this context that has no answer yet, `work:…` as `runtime.unanswered` lists it | Bring it [to its end](#requests-without-an-answer), then erase again. |

A request that was owed its answer keeps its receipt until the reply was taken. So
does one of this context until it has its answer: erased before, it could not take
the answer any more. An answer that was given by hand may be erased too. If the
other context answers after that, its reply is done, and nothing is kept of it here.

**An answer is erased together with its request**, also if `about` picks only the
answer. An answer whose request is still being delivered waits for that, and
`waiting` names the request.

An outlet's item paused as `rejected erased` is a request that was sent again,
by a restored database for example, after the other context had erased it. It ran
nothing there, and the other context's answer is gone. This one may have it: a
node can stop between the answer and the record of the delivery. Erase the person here too: delete the
item's row, and call `runtime.erase`.

`unread` names the workflows with a command that `about` could not read. The
person may be in one. Teach `about` the workflow or the old format; a workflow
that the code does not have any more counts too.

### What stays outside the tables

`runtime.erase` changes rows. The bytes stay for a while in:

- **data files**, until `VACUUM` and reuse of the page; `VACUUM FULL` rewrites
  them and takes an exclusive lock;
- **the WAL and its archive, and standbys**, until those files are recycled or
  expire;
- **the planner's statistics** (`pg_statistic`), which hold samples of columns.
  `ANALYZE` replaces them, but not for a table that is empty by then;
- **backups**, until they expire;
- the logs of PostgreSQL and of the application.

In one run of `consumers/ledger/run.sh` 15 data files and one WAL file held the
person after the erasure. After `VACUUM (FULL, ANALYZE)` it was one data file, the
statistics of a table that had become empty, and two WAL files.

If that is not enough, encrypt personal data in the codecs with a key for each
person, and destroy the key: that covers backups and the WAL too. Shire has
nothing for it, and does not test it.

### After a restore, and in a copy

**A database restored from before an erasure has the person again.** So has a
copy that was made before it, [detached](#a-copy-beside-the-original) or not. Run
the whole list of erasures there before it serves. An ID that was erased before
the backup is still known.

A message that the restored database sends again to a context that has erased it
runs nothing there. Over `link.request` it is paused as `rejected erased`, and you
delete its row. Over `link.forward`, where nobody waits for an answer, it counts as
delivered.

## Backup and restore

Prefer a dump of the whole database: it holds the context's schema and
Cigogne's history together. For one context take two dumps, because `-t`
switches `-n` off in a single command:

```sh
pg_dump -Fc -n loans -f loans.dump
pg_dump -Fc -t public._migrations -f history.dump
```

### Recovery checklist

A restored receiver may have lost a command that its sender considers
complete. A restored sender may have lost a receipt for work already applied
elsewhere. An asynchronous failover can produce the same gap.

**Before exposing the restored database to traffic**, stop affected producers
and delivery workers on all nodes, including senders in other contexts.
Keep external effects disabled. A pending ordered message can otherwise
arrive before a predecessor that the receiver lost. Keep the old writer
fenced. If you intend to run both copies, use the
[separate copy procedure](#a-copy-beside-the-original).

#### Bring back the database


- **Verify deployment identity before the first open.** Check the single
  `id` in the schema's `shire_deployment` against the original deployment.
  A backup taken between migration and first open has no ID. Opening it
  generates a new one, so the same command can produce different outgoing
  IDs and a listener can apply it twice. If the ID is missing or different,
  stop. Use a backup with the original identity or reconcile the affected
  work explicitly before allowing any delivery.
- **Restore the history too.** Without it `cigogne all` starts from the first
  file, fails because the tables exist, and changes nothing. The name of the
  view `shire_revision_<n>` says which release the schema is at.
- If the history names contexts that you did not restore, Cigogne believes they
  are installed. Delete their rows by name, and `cigogne all` creates them.
- Restore the roles and grants. Deploy the release that the schema is at, or
  apply the later ones.
- **Run `ANALYZE`.** A dump holds no statistics, and the planner reads the large
  tables in a slower way until it has them. An erasure over a million receipts
  took 15 seconds without them and 5 with them.
- **Recreate the stores and links** in processes that used this database.
  Old processes may remember links absent from the restored database.
  A missing subscriber row blocks copying and appears as
  `unlinked <event>/<name>` in `runtime.queues`. Rebuild the links with
  workers stopped. Check [subscriptions](#a-sender-of-events) before
  allowing delivery.

#### Reconcile work before restarting workers

1. **Inventory missing inputs.** For each sender, list candidate receipts
   for the outlet or subscription (`<event>/<name>`) beginning before the
   backup started. Include the time needed for clock differences and
   in-flight transactions. For example, on the sending desk:

   ```sql
   SELECT id FROM desk.shire_journal
   WHERE machine = 'questions' AND recorded_at > '2026-12-22 09:55+00'
   ORDER BY recorded_at;
   ```

   This is a search window. It cannot establish the original route,
   dependency order or whether a business operation succeeded.
2. **Check the original destination and delivery kind.** `runtime.send_again`
   uses the **current** receiver and the old ID. Verify the destination
   deployment, address, mapping and request mode for each delivery.
   If a subscription moved from A to B, restoring B must not replay work
   delivered only to A. A manual delivery replayed through a new request
   link can create an obligation that the sender never lists. Consult
   release records and receiver receipts. If the route cannot be proved,
   stop automatic replay and reconcile the business records.
3. **Recover predecessors first.** Reconstruct required order across
   outlets. A delivered predecessor has left the sender's queue, so it
   cannot block later work there. If the recipient lost an opening command,
   restore it before delivering the close. Where order is unknown, reconcile
   the state before issuing more commands.
4. **Offer only verified work.** On the sender call `runtime.send_again`
   with the delivery receipt ID and the correct link. A receiver retaining
   the same ID and input can recognize a repeat. A receiver that lost it
   may decide again on different facts. An external service must still
   remember the ID. Check the receiver's outcome after each repair.
   `Ok(Nil)` alone does not establish that the outcome matches the original.
5. **Reconcile late answers in both directions.** Compare
   [unanswered requests](#requests-without-an-answer) of every age with
   the responder's obligations, receipts and pending replies. A verified
   resend of a settled request can return the answer immediately. Do not
   submit the request directly at the responder. It would lose the
   identity of the asker. If the responder has erased the request, see
   [how to resolve an unanswered request](#requests-without-an-answer).
6. **Resolve mismatches.** For `ReusedId` or `rejected reused id`, compare
   the original and current input, answer, mapping and codec. A release
   using `codec.upgrade` can encode the same answer as `Current`.
   Reconcile genuine differences before issuing a corrective command.
7. **Verify and resume.** Finish manual resends, repeat the
   [erasure list](#after-a-restore-and-in-a-copy) and check application rows.
   Reconcile due work before starting workers. Overdue deadlines can run
   immediately. Check receipts, queues and outstanding answers, then
   restore traffic and external effects in the agreed order.

The [recovery example](examples/src/recovery.gleam) restores one schema with
pending work. It does not reconstruct delivery history across databases.

#### A sender of events

A subscription that is younger than the backup is gone. The next `runtime.link`
begins it again from that moment. [Rebuild the links](#recovery-checklist)
before starting workers.

- **Copies retain their IDs only with the original identity.** Preserve
  the sender's deployment ID, event name and key, and subscriber name. An event that is announced or imported again is a
  repeat for a listener that had it.
- **An event that the backup holds as copied** is not copied for it again. If the
  listener has not had it, [import the past](STORAGE.md#the-past-of-a-new-listener).
- **An import pauses a row that has changed** since the listener had its event. The
  copy has the ID of the first one and another text, so it stops with
  `rejected reused id`. Compare the row with what the listener has. If it is the
  same thing in a later state, delete the copy's row as the owner, and tell the
  listener what changed as your application does it on any day. If it is another
  thing under a key that was used before, such as an order number that the restored
  database gave a second time, the listener has the first one: give the second a new
  key, and announce that.
- **The code must have the name that it had.** While the subscription is there,
  another name is refused. The restored database knows of none, takes a new name
  for a new subscriber, and the listener has each event twice.
- **`subscribe_again` must still stand in the code.** The restored database does not
  know that twice was meant, and refuses a plain `subscribe` for the second name.

A subscription that was **ended after the backup** is active again, and its copies
add up until somebody serves them. End it again with `event.unsubscribe`, and delete
what waits with `event.discard`.

A subscription that was **moved after the backup** has its old address again, and the
link of the present release is refused. Reconcile the old and new receivers before applying
[`event.retarget`](STORAGE.md#a-listener-at-another-address) again. Copies that the new
address has had are repeats for it. But a copy that waited in the backup, and that the
old address took before the move, goes to the new address too. In two contexts it then
has its effect twice, and Shire cannot tell. The receipts of the old address name those
copies, as `input:shire:<sender's context>:<ID of the copy>`.

### A copy beside the original

A copy is a database that runs while its original does too: a dump restored for
staging, a clone, a database made from a template that was in use.

**Shire cannot notice a copy by itself.** Both hold the same identity and the
same waiting messages, so a worker on the copy sends what the original sends
too. The receiver then takes one of the two for a repeat, and what the copy
sends later can be lost, or make the original's message a repeat.

**Before a copy starts a worker, detach it, or give it no way to the
receivers.** Call `runtime.detach(store, copy: "staging")` on the copy, before
`link`, `connect` and the worker. In one transaction it gives the
copy a new identity and pauses what waits in its outlets, the events that wait to
be copied and the copies for subscribers, with the reason `copied`: the original
sends that. Deadlines and messages for the definition's own
workflows go on. Anything else is paused too, so a definition older than the
copy's data holds back more, and never sends what it does not know: if one of
those was for a workflow, `resume` it. To hold back what waits in a copy that is
already detached, detach it again under another name. If it is stopped, nothing of it stays, so run it again. The same name again
changes nothing, so the program that serves the copy may call it at every
start. A copy made anew from the original is detached anew under the same name.
Give each other copy a name of its own, also a copy of a copy.

A paused item of a copy is a message that its original sends. Leave it, delete
it, or `resume` it if the copy has receivers of its own. A message of the
definition's own that [follows it](#an-item-that-waits-for-another) waits until then. That holds for every
item in an outlet, also for one that was paused before the copy was made and
keeps its first reason.

**Replies that are owed stay with the original.** `detach` also pauses the
replies that wait in the copy, and forgets who asked for what is still open:
the copy may settle that, and tells nobody, unless a context that is linked to
the copy sends it the request again. The original's askers are linked to the
original, so the copy gets no request of theirs. What the original had asked of
another context is answered to the original. The copy never hears of it, so an
instance that waits for such a reply waits until its own deadline. In the copy
`runtime.unanswered` lists such a request, and you can [give it an
answer](#requests-without-an-answer).

**An import at a detached copy is new to its listeners.** The copy's identity is in
the IDs of its events. So a listener that has had the past from the original, or a
copy of it, takes everything a second time from `event.import_past` at the copy. Import
there only for listeners of the copy's own that begin without that past.

## On SchemaChanged

The fault has no detail. Ask
[`runtime.compare`](#comparing-code-with-a-database), or look at the views and
formats:
`SELECT viewname FROM pg_views WHERE schemaname = 'loans'` and
`SELECT * FROM loans.shire_formats`.

| What you find | Cause | Action |
| --- | --- | --- |
| No schema, or no views | Not installed, or another database | Apply the migrations. |
| `shire_revision_<n>` with another number than the code's | The release was not applied, or the node is of another release | Apply the release, or deploy the code that matches the database. |
| The same number, but another format in `shire_formats` | A message format changed and nobody raised the revision | Restore the format, or raise the revision and release it. |
| Another `shire_engine_<n>` | Another version of Shire made these tables | Deploy the matching Shire. |
| All of these match | One of Shire's own tables was changed by hand: a column, key, index or constraint, row-level security, or an unlogged table | Compare with the migration file `shire_<schema>_1` and undo the change. An extra index that is not unique does no harm. |

On a node that was already running, `SchemaChanged` means that a release was
applied or undone. Replace the node.
