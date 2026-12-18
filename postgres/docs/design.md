# shire_postgres: design

The Postgres backend of shire: every promise of shire's backend port
(`shire/backend`) kept on PostgreSQL, through `pog`. It is built on
shire's public API alone: the port, a storage's turn (`backend.native_of`,
`backend.storage_turn`), stored ids (`contract.id_key`,
`backend.id_from_key`); its test suite runs on it the scenarios every
backend of shire must pass (the package `shire_conformance`). shire's own design says what a backend
promises; this one says how this backend keeps it.

## The module

`shire_postgres`:

- `schema(name)`: a schema name, checked to be a plain lowercase SQL
  identifier, and always quoted where it is written into SQL.
- `store(state_machine:, connection:, schema:)`: the schema that holds one
  state machine's rows, and the pool that reaches them. Several stores may
  name the same schema. A state machine may have its own database and pool.
  `lock_budget(store, budget)` sets how long a turn waits for its
  partition's lock (1 millisecond to 4 seconds; 1 second by default).
- `backend(stores:, clock:)`: a backend over one store per state machine it runs
  or reads, on `clock` (`wall_clock` in production; a manual clock in
  tests).
- `migrations(schema)` and `install(pool, schema)`: the versions of the
  tables, as migration text an application applies with its own tool,
  and their install or upgrade by the library, once per schema whatever
  the state machines it holds; installing again changes nothing. A start
  refuses tables that are missing or at another version (below,
  Versions and steps).
- The port's `document`: a partition's one document of shire's
  `storage.document`, as one row of `shire_documents`, read and written
  in the turn's own transaction; a query's cannot be written.
- `connection(turn)`: the connection an author's own SQL storage loads and
  saves with: in a turn, the turn's transaction; in a query, the state machine's
  pool, read only.
- `kind`: the kind of this backend and of its storages (`runs_on`).

## Where things live

A schema holds one or more state machines; the usual choice is one schema
per bounded context, all its state machines in it, under one role and one
list of migrations. A state machine may also have a schema alone.
Everything the backend keeps for a state machine lives in its store's
schema, in tables named `shire_*`: one row per partition (its lock, and how
many lines and turns it wrote), each turn's record, each line, the timers,
its places in what it reads, its outside calls, the answers it owes, its
scan marks, its edges' starts, the tracks of its work, and the states a
`storage.document` keeps. Each of those rows carries the name of the state
machine it belongs to, first in every key and every index, and every
statement names it: two state machines in one schema are as apart as in
two schemas, and the same partition text in both is two partitions, with
two lock rows. What belongs to the schema and not to a state machine is
its version row and the two sequences that order tracks and answers owed.

A reader's place in a source partition, its scan marks, and the tracks of
its work live in the reader's schema, as the reader's rows: a delivery's
turn commits in the reader's database and moves the reader's place in that
same commit. A source's lines are read from the source's outbox, as the
source's rows, through the source's own store, whether source and reader
share a schema or not. So every statement on a state machine's rows runs
through that state machine's own pool, and a role needs grants on the
schemas of the state machines it runs only, whether they read others or
not. Rows only open work needs are deleted in the commit that closes the
work (below); nothing else is ever deleted.

```
  reader's store                          source's store
  ┌──────────────────────────────┐        ┌──────────────────────────┐
  │ partitions  records  outbox  │  walk  │ outbox (tx, partition,   │
  │ timers  calls  owed          │ ◄───── │         seq)             │
  │ places  marks  edges  tracks │        │ partitions ...           │
  └──────────────────────────────┘        └──────────────────────────┘
     a delivery's turn commits here:
     the receiver's state, its record, its lines,
     and its place moved past the line
```

## A turn

One transaction on the state machine's pool. Its first statement reads the
tables' version, takes the partition's row lock, with the lock timeout set
inside that same statement, and reads how many lines the partition wrote;
tables at another version refuse the turn, and a lock not taken in time
is `LockNotTaken`, and nothing was written. Its second reads the session:
the record under the entry's id and the partition's timer rows. Then the
turn's work runs; then
the record, the lines (numbered after the partition's last, which the lock
makes safe to read) and the timer changes are written, and the transaction
commits.

- "Busy" is exact: the lock timeout is set inside the lock statement.
- The lock writes the partition's row only when it creates it: a new
  partition's row is inserted, and its creator holds it until it commits;
  an existing row is locked (`FOR NO KEY UPDATE`, the strength the commit's
  own update takes), not written. The commit then writes the row once: its
  count of turns and of lines. A turn that waited on a row another turn
  created after the lock statement began cannot see it in that statement;
  it locks it in a second one, a round trip only that race costs. A first
  turn that rolls back leaves no row.
- An overrun after the lock is bounded by the pool's own checkout limit;
  there is no watchdog process. The lock budget stays below that limit.
- Whether the commit was sent decides the answer: any failure before it is
  certain (nothing written); a commit sent and unanswered is
  `OutcomeUnknown`.
- Every operation, a turn or a read, gets its connection one way: one whose
  connection turns out closed before anything of it reached the database
  is tried again on another checkout.
- Outside a turn, each operation is one statement or one short
  transaction. A bookkeeping write that fails may have been done; each is
  idempotent, so doing it again is safe.

## How each operation of the port is kept

The tables, by role, each keyed first by the state machine: an outbox of
lines with a primary key on `(state_machine, partition, seq)` and an index
on `(state_machine, tx, partition, seq)`, `tx` being the writing
transaction's id; marks per source; places per source and partition
(`next`, `upto`, `head`, and a schedule); timers keyed by `(state_machine,
partition, signal)`, `signal` being the timer as its codec wrote it, where
an arming bumps the row's generation; calls per line; answers owed; tracks
per piece of work. The columns
`schedule, ends, holder` of a place, a timer or a call are a `Schedule`:
its state, when its pause or lease ends, and its holder. Whether a row is
offered (`backend.offered`, `backend.call_offered`) is rendered as SQL
over those columns.

| Operation      | Realised as                                                                                                                                                                                     |
| -------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `installation` | the version row of the store's schema                                                                                                                                                           |
| `turn`         | the transaction above                                                                                                                                                                           |
| `query`        | one `REPEATABLE READ, READ ONLY` transaction on a connection of the state machine's pool, got the way a turn gets one: the partition's count of turns and its armed timers, then the read       |
| `recorded`     | the record of the partition under the id                                                                                                                                                        |
| `survey`       | one statement in the reader's schema: its marks; per source the places behind and offered, the longest behind first (a partial index); its armed timers due and offered, the earliest due first |
| `walk`         | one statement in the source's schema, per reading the source's lines past the mark and older than the snapshot's `xmin`, in `(tx, partition, seq)` order, on that index                         |
| `frontier`     | the snapshot's `xmin`, as the mark `(xmin, "", 0)`                                                                                                                                              |
| `starts`       | an insert of each edge's start unless kept, then the starts kept, in one statement                                                                                                              |
| `note`         | the places noted and the marks moved forward in one transaction; a mark another copy is writing is skipped, never waited for                                                                    |
| `claim`        | one statement in the reader's schema over its places, timers and calls                                                                                                                          |
| `advance`      | the place moved past its line only where its head is that line, and then the open track of the delivery deleted, in one statement                                                               |
| `begin_call`   | one update of the call's row where offered, keeping a begun instant already set, that says whether this copy began it                                                                           |
| `release`      | the holder's claims on places, timers and calls let go, in one statement                                                                                                                        |
| `line`         | the outbox row of the line                                                                                                                                                                      |
| `track`        | the track of the work                                                                                                                                                                           |
| `keep_track`   | the place or the timer row rescheduled, and the track written only if that update found the row, in one statement                                                                               |
| `unpark`       | one transaction, as for a person's act below: the work's row rescheduled and its track written, as `keep_track` does                                                                            |
| `pass_over`    | one transaction, as for a person's act below: the place moved, the timer spent, or the call's row deleted; the answer's line, if one is owed; the track                                         |
| `set_aside`    | the tracks not open, in the order recorded                                                                                                                                                      |
| `unread`       | the lines addressed to a state machine none of the readers is                                                                                                                                   |
| `contents`     | one `REPEATABLE READ, READ ONLY` transaction: the partitions written, then their lines, timers and calls, read in time linear in the lines                                                      |
| `owed`         | the answers owed still open, by partition and the order owed                                                                                                                                    |

A turn's session is read once, under the lock, before the turn's work
runs: the record under the entry's id and, in the same statement, the
partition's timer rows, armed, disarmed or fired, by key. Every turn pays
that one statement, whatever it then does with them, and no turn pays
another for its timers: a firing, an arming and a workflow's move read
the rows the session holds. The rows are given as stored; no timer's
value is read here, so a row whose value no longer reads is the turn's to
judge. `owed` reads the answers owed in the order owed, only in a turn
that settles one.

A row of the partition whose own columns this backend cannot read (a
record's or a timer's chain written by hand) fails that statement the same
way on every try: the turn ends as `TurnCrashed`, so the work it holds back
is counted and parked for a person rather than tried for ever as a store
that did not answer. Every turn of the partition reads that statement, so
all of them stop until the row is mended; other partitions run.

A call's row and an answer owed are rows of the calling or owing state
machine, in its schema, written in the turn that calls or owes, changed
only by the statements that begin, claim or reschedule a call, and
deleted under the partition's lock by the commit that closes them: the
one that stores the call's result (or a person's skip), the one that
settles the answer. So their tables hold open work only, and a system that
owes nothing and calls nothing pays one probe each. A call with a line and
no row is done: its result's record, or its skip's track, says how. The
commit that passes a piece of work (its delivery, its firing, its result
stored) deletes the open track of its tries in the same statement; the
statement of a turn that disarms a timer, or arms it anew, deletes the
track of the instance it replaces, open or parked, after it wrote the
timer's row: that instance can never fire. The track of work a person
skipped stays.

A person's act (`unpark`, `pass_over`) writes only while the work still
waits, parked, where the person saw it. It takes its locks in the order a
turn takes them, and decides under them:

1. with an answer owed (a skip of an ask or a call), the lock of the
   partition that owes it, by the statement a turn takes it with;
2. the row the work waits at, `FOR UPDATE`, only if it still waits there:
   the reader's place whose head is the line, the timer row armed as the
   instance, or the call's row;
3. the work's track, `FOR UPDATE`, only if it is parked.

If either row is not found, the transaction rolls back, nothing is
written, and the act says so (`False`; `system` answers `NotParked`).
Each read after a wait sees what the writer before it committed, so of
two acts on one piece of work, or an act and the turn of the partition
that answers it, the second finds the work gone and writes nothing: an
ask is answered once. A turn locks the partition, then the place or the
timer row, then the track (a timer's statement writes the row before it
deletes the track); `keep_track` updates the row before it writes the
track; so no two of them wait on each other in a cycle. A retry and a
skip of a firing take no partition lock: no answer is owed for one, and a
turn of its partition that holds the lock has not yet written the timer
row, or the act waits for it.

`watched` counts a state machine's rows of each table in the same
statement as its backlog: exactly up to 1,000 rows, through the key's
index; past that, an estimate from the statistics (the table's live rows
by the statistics collector, times the state machine's share of the table
in the last `ANALYZE`, the whole table before one), never fewer than
counted. It never scans a table.

A walk reads only lines older than its snapshot's `xmin`: the id of the
oldest transaction still open that has written, on the whole server, in
any database, by any role or application. A transaction with a smaller
`tx` than a line's may still commit after it, so a walk takes a line only
once every older transaction has ended, and never passes over one that
commits late; the price is that while any write
transaction stays open, every line committed after it began waits, for
every reader, and is delivered once it ends. Nothing is lost. Such lines
are not behind on any place, so they are not in `lag`: `watched` counts
them, from the same statement and the commit-order index (up to 1,000 per
state machine counted, 1,001 past that), with the turn of the oldest, and
`system.watch` reports them as `held_back`. A read-only transaction, or
one that has not written yet, holds nothing back.

## Versions and steps

The tables carry one version per schema, in `shire_version`. Version 13
is the first a deployed store can hold: `migrations` lists it first, as
the statements that create the tables, then one step per later version,
each upgrading the tables of the version before it in place and keeping
what they hold. The current version is the last of that list, so it
cannot be raised without a step. A store holds work that must survive
every later release, so every change of the tables from now on is a new
step, never an edit of a version published, and carries its proof that
an upgraded store equals a fresh one (Tests, below).

- A step is one transaction: it takes the schema's install lock (an
  advisory lock on the schema's name), refuses tables at any version but
  the one it upgrades, applies its statements, and records its version
  last. A step that fails, or whose connection is cut, leaves the tables
  and their version as they were; one that ran is never run again, by
  `install` or by a migration tool. The first version records itself
  last too, so tables created in part have no version.
- `install` applies, one transaction each, the versions above the one
  installed; any number of copies may run it at once. It refuses tables
  newer than it knows (`NewerThanKnown`), tables older than version 13
  (`OlderThanKnown`: no step exists, the store is drained and installed
  afresh), and tables of the library with no version recorded
  (`HalfInstalled`), and changes nothing then.
- Who runs steps: the deploy, before the copies of the new release start,
  by `install` (or a migration tool applying `migrations`), as a role that
  owns the schema's tables. The copies' role has only the grants below:
  a start reads the version and refuses any other (`NotInstalled`, with
  the version expected and found); it never installs.
- Every write checks the version, at no round trip of its own: the
  first statement of each transaction that writes (a turn's lock, a
  person's act), and each write outside a transaction, reads the version
  first and fails whole at any version but the copy's, writing nothing.
  A turn answers `Unanswered`, any other write `StoreDown`, both saying
  the two versions; `system` passes them on as a store that does not
  answer this copy (`NotWritten(Unavailable)`, a store error), and its
  driver backs off and retries, holding no claim. Reads do not check: a
  read writes nothing, and what a copy at another version reads of an
  upgraded store it cannot act on.
- Race-free against a step: a statement locks the tables it names
  before it takes its snapshot, and keeps the locks until its
  transaction ends. A step locks `shire_version` exclusively first of
  all, until it commits; every write's first statement names it first.
  So a write that read the version before the step began commits before
  the step goes on, and the step upgrades what it wrote; a write that
  comes after waits for the step's commit, then reads the version it
  recorded and is refused. The lock of the version is shared by every
  write and costs a turn what reading any table costs: shared locks never
  wait for each other, and nothing is written to take one.
- A rolling deploy: the step may be applied while the copies of the
  previous release run. Once it commits they write nothing more, and the
  work they had taken goes to the new copies when their claims lapse; a
  copy of the previous release that starts after it refuses the newer
  tables, and a new copy that runs before it is refused until it
  commits. The step waits for the writes in flight (a turn ends within
  its pool's checkout limit; an act or a single write at once), and
  every write of the schema waits for the step while it runs. Every step
  stops the previous release's writes, even one its code could read and
  write (a nullable column, a new index or table): a step changes the
  version.

## Grants

A schema is the unit of grants: the role of the state machines a schema
holds (of a bounded context, usually) needs exactly these, on that schema,
and none on any other schema, whether its state machines read others or
not. State machines that share a schema share its role, and nothing in the
database keeps one of them from another's rows: keep apart in schemas what
must be apart in grants.

- `USAGE` on the schema, and on its `shire_track_order` and
  `shire_owed_order` sequences;
- `SELECT` on `shire_version`;
- `SELECT` and `INSERT` on `shire_records` and `shire_outbox`, which are
  written once and never changed, and `UPDATE` of the `answer` column of
  `shire_records` only;
- `SELECT`, `INSERT` and `UPDATE` on `shire_partitions`, `shire_timers`,
  `shire_places`, `shire_calls`, `shire_marks` and `shire_tracks`, and on
  `shire_documents` when the state machine keeps its states with
  `storage.document`;
- `SELECT`, `INSERT` and `DELETE` on `shire_owed`, whose rows are written
  once and deleted when settled;
- `DELETE` on `shire_calls` and `shire_tracks`, whose rows only open work
  needs;
- `SELECT` and `INSERT` on `shire_edges`.

The process that runs a reader holds the source's store too, with the
role of the source's schema.

Why sharing a schema keeps `walk`'s order: a line's `tx` is the id of the
transaction that wrote it, which the whole database numbers, not a
sequence of the schema; a walk reads one source's lines in `(tx,
partition, seq)` order below the snapshot's `xmin`, through the outbox
index led by the source's name, whatever other state machines write to
the same table. The two sequences of a schema only order tracks and
answers owed within one state machine's rows, and a shared sequence keeps
that order.

## Operating

- Deliveries wait for the oldest open write transaction on the server
  (above): a long migration, a batch job, or a session left idle in a
  transaction after a write, in any database of the server, pauses every
  delivery until it ends, and `held_back` in `system.watch` grows old.
  Alert on its `oldest`. Bound the other workloads that share the server
  with `idle_in_transaction_session_timeout` and `transaction_timeout` on
  their roles or databases, and run long migrations when a pause of
  deliveries is acceptable, or give shire a server of its own. Who holds
  it: the row of `pg_stat_activity` whose `backend_xid` is oldest, or a
  prepared transaction in `pg_prepared_xacts`; seeing another role's
  `xact_start` needs `pg_read_all_stats`.
- Keep each pool's checkout limit above the lock budget, and do not set
  `transaction_timeout` or `idle_in_transaction_session_timeout` on its
  connections. The pool library keeps a connection the server closed; the
  backend tries an operation that met one again on another connection, but
  each connection the server closes stays dead in its pool. After the
  database restarted, or dropped connections, restart the copies (or their
  pools) when convenient. A turn's own transaction is bounded by the
  checkout limit, so shire's connections hold deliveries back only that
  long, except a copy frozen in the middle of a turn: it holds them until
  it resumes or its connection is closed.
- The tables carry a version. A start refuses tables at another version,
  and every write of a running copy does: run `install` (or apply
  `migrations` with your migration tool) as the role that owns the
  tables, then start the new copies and stop the old, which write
  nothing from the step's commit on (Versions and steps, above). A step
  pauses every write of its schema while it runs. Never start a release
  older than the store's version.
- `pog` and `pgo` are pinned to the versions this backend's behaviour was
  measured on (the transaction lease, how a commit is reported, a
  connection the server closed); widening either needs the tests that
  measure it run again.

## Tests

- `test/conformance_test.gleam` runs every scenario of
  `shire_conformance` (a dev-dependency, by path) on this backend's rig,
  `rig.postgres()` in `test/rig.gleam`, twice: once with every state machine
  a backend meets in one fresh schema of the backend's own, and once
  (`rig.postgres_apart()`) with each state machine in a fresh schema of its
  own.
  Without a test database the scenarios are skipped and the run says so once;
  `SHIRE_REQUIRE_POSTGRES=1` makes that a failure.
- `test/postgres/upgrade_test.gleam` keeps the versions honest: every
  published version is recorded under `test/postgres/versions/` and fails
  the run when it differs from its record (a version not yet recorded is
  written by `SHIRE_RECORD_VERSIONS=1 gleam test`); a store made from each
  recorded version is upgraded by `install` to a catalog (tables, columns,
  types, defaults, indexes, constraints, sequences, grants) equal to a
  fresh install's. With a step of its own, it shows a step that fails or
  is cut off changing nothing, copies upgrading at once applying it once,
  newer, older and half-installed tables refused, every write of a copy
  at another version refused with nothing written, a turn in flight
  holding a step back and a turn during a step refused after it, and the
  reference flow's work in flight, its old copy still running through
  the upgrade and refused, finished exactly once by the new one.
- The other tests under `test/postgres/` show what only this backend can:
  schema names, installing and migrating the tables, state machines that
  share a schema kept apart (`shared_schema_test`), the lock and its
  budget, statement errors and lost connections inside a turn, a lost
  commit reply, the grants, round trips per delivery and per watch, the
  lines a transaction open in another database holds back, a caught-up reader's
  cost whatever the store holds, an author's own SQL storage, and random
  sequences of port operations compared with the memory backend.
- `scripts/test-db.sh start|stop|status` keeps a private cluster for
  these tests in `.test-db/` of this package, on 127.0.0.1, port
  `SHIRE_TEST_PGPORT` (54421 by default), with a fresh `shire_test`
  database at each start. Never run two suites at once on one test
  database: each holds back the other's lines with its open transactions.
- `flow_chaos` runs copies of shire's reference flow as OS processes
  under a seeded plan of faults, then audits; `flow_bench` and
  `shire_bench` print rough numbers. None of them is a test.
