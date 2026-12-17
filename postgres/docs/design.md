# canton_postgres: design

The Postgres backend of canton: every promise of canton's backend port
(`canton/backend`) kept on PostgreSQL, through `pog`. It is built on
canton's public API alone: the port, a storage's turn (`backend.native_of`,
`backend.storage_turn`), stored ids (`contract.id_key`,
`backend.id_from_key`); its test suite runs canton's own scenarios
(`test/conformance/`) on it. canton's own design says what a backend
promises; this one says how this backend keeps it.

## The module

`canton_postgres`:

- `schema(name)`: a schema name, checked to be a plain lowercase SQL
  identifier, and always quoted where it is written into SQL.
- `store(context:, connection:, schema:)`: where one context's tables are,
  and the pool that reaches them. A context may have its own database and
  pool. `lock_budget(store, budget)` sets how long a turn waits for its
  partition's lock (1 millisecond to 4 seconds; 1 second by default).
- `backend(stores:, clock:)`: a backend over one store per context it runs
  or reads, on `clock` (`wall_clock` in production; a manual clock in
  tests).
- `migrations(schema)` and `install(pool, schema)`: the tables as migration
  text an application applies with its own tool, and their install for
  tests. A start refuses tables that are missing or at another version.
- The port's `document`: a partition's one document of canton's
  `storage.document`, as one row of `canton_documents`, read and written
  in the turn's own transaction; a query's cannot be written.
- `connection(turn)`: the connection an author's own SQL storage loads and
  saves with: in a turn, the turn's transaction; in a query, the context's
  pool, read only.
- `kind`: the kind of this backend and of its storages (`runs_on`).

## Where things live

Each context has a schema of its own. Everything the backend keeps for a
context lives in that schema, in tables named `canton_*`: its version, one
row per partition (its lock, and how many lines and turns it wrote), each
turn's record, each line, the timers, its places in what it reads, its
outside calls, the answers it owes, its scan marks, its edges' starts, the
tracks of its work, and the states a `storage.document` keeps.

A reader's place in a source partition, its scan marks, and the tracks of
its work live in the reader's schema: a delivery's turn commits in the
reader's database and moves the reader's place in that same commit. A
source's lines are read from the source's outbox through the source's own
store. So every statement on a context's tables runs through that context's
own pool, and a context's role needs grants on its own schema only, whether
it reads another context or not. Nothing is ever deleted.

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

One transaction on the context's pool. Its first statement takes the
partition's row lock, with the lock timeout set inside that same statement,
and reads how many lines the partition wrote; a lock not taken in time is
`LockNotTaken`, and nothing was written. Then the turn's work runs; then
the record, the lines (numbered after the partition's last, which the lock
makes safe to read) and the timer changes are written, and the transaction
commits.

- "Busy" is exact: the lock timeout is set inside the lock statement.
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

The tables, by role: an outbox of lines with a primary key on
`(partition, seq)` and an index on `(tx, partition, seq)`, `tx` being the
writing transaction's id; marks per source; places per source and
partition (`next`, `upto`, `head`, and a schedule); timers keyed by
`(partition, signal)`, `signal` being the timer as its codec wrote it, where an arming bumps the row's generation; calls
per line; answers owed; tracks per piece of work. The columns
`schedule, ends, holder` of a place, a timer or a call are a `Schedule`:
its state, when its pause or lease ends, and its holder. Whether a row is
offered (`backend.offered`, `backend.call_offered`) is rendered as SQL
over those columns.

| Operation      | Realised as                                                                                                                                                                                     |
| -------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `installation` | the version row of the context's schema                                                                                                                                                         |
| `turn`         | the transaction above                                                                                                                                                                           |
| `query`        | one `REPEATABLE READ, READ ONLY` transaction on a connection of the context's pool, got the way a turn gets one: the partition's count of turns and its armed timers, then the read             |
| `recorded`     | the record of the partition under the id                                                                                                                                                        |
| `survey`       | one statement in the reader's schema: its marks; per source the places behind and offered, the longest behind first (a partial index); its armed timers due and offered, the earliest due first |
| `walk`         | one statement in the source's schema, per reading the lines past the mark and older than the snapshot's `xmin`, in `(tx, partition, seq)` order, on that index                                  |
| `frontier`     | the snapshot's `xmin`, as the mark `(xmin, "", 0)`                                                                                                                                              |
| `starts`       | an insert of each edge's start unless kept, then the starts kept, in one statement                                                                                                              |
| `note`         | the places noted and the marks moved forward in one transaction; a mark another copy is writing is skipped, never waited for                                                                    |
| `claim`        | one statement in the reader's schema over its places, timers and calls                                                                                                                          |
| `advance`      | the place moved past its line only where its head is that line                                                                                                                                  |
| `begin_call`   | one update of the call's row where offered, keeping a begun instant already set, that says whether this copy began it                                                                           |
| `release`      | the holder's claims on places, timers and calls let go, in one statement                                                                                                                        |
| `line`         | the outbox row of the line                                                                                                                                                                      |
| `track`        | the track of the work                                                                                                                                                                           |
| `keep_track`   | the place or the timer row rescheduled, and the track written only if that update found the row, in one statement                                                                               |
| `pass_over`    | one transaction: the place moved or the timer spent; with an answer owed, the partition's lock as a turn takes it and the answer's line; the track                                              |
| `set_aside`    | the tracks not open, in the order recorded                                                                                                                                                      |
| `unread`       | the lines addressed to a context none of the readers is                                                                                                                                         |
| `contents`     | one `REPEATABLE READ, READ ONLY` transaction: the partitions written, then their lines, timers and calls, read in time linear in the lines                                                      |
| `owed`         | the answers owed still open, by partition and the order owed                                                                                                                                    |

In a turn's session, `armed` reads the partition's armed timers by key,
and `owed` its answers owed in the order owed.

A call's row and an answer owed are rows of the calling or owing context's
own schema, written in the turn that calls or owes, and each changed only
under the partition's lock (a result stored, an answer settled) or by the
one statement that begins a call. Both are found by partial indexes over
the rows still open, so a system that owes nothing and calls nothing pays
one probe each.

## Grants

A context's role needs exactly these, on its own schema, and none on
another context's:

- `USAGE` on the schema, and on its `canton_track_order` and
  `canton_owed_order` sequences;
- `SELECT` on `canton_version`;
- `SELECT` and `INSERT` on `canton_records` and `canton_outbox`, which are
  written once and never changed, and `UPDATE` of the `answer` column of
  `canton_records` only;
- `SELECT`, `INSERT` and `UPDATE` on `canton_partitions`, `canton_timers`,
  `canton_places`, `canton_calls`, `canton_owed`, `canton_marks` and
  `canton_tracks`, and on `canton_documents` when the context keeps its
  states with `storage.document`;
- `SELECT` and `INSERT` on `canton_edges`.

The process that runs a reader holds the source's store too, with the
source's own role.

## Operating

- Keep each pool's checkout limit above the lock budget, and do not set
  `transaction_timeout` or `idle_in_transaction_session_timeout` on its
  connections. The pool library keeps a connection the server closed; the
  backend tries an operation that met one again on another connection, but
  each connection the server closes stays dead in its pool. After the
  database restarted, or dropped connections, restart the copies (or their
  pools) when convenient.
- The tables carry a version. A start refuses tables at another version;
  apply the migrations of the new release (`migrations`) with your
  migration tool before the new copies start. A version with no step from
  the one installed (the current one has none from any earlier version) is
  installed in a drained store.
- `pog` and `pgo` are pinned to the versions this backend's behaviour was
  measured on (the transaction lease, how a commit is reported, a
  connection the server closed); widening either needs the tests that
  measure it run again.

## Tests

- `test/conformance` is a symbolic link to canton's `test/conformance`:
  every scenario canton runs on memory runs here on this backend, through
  `test/rig.gleam`, the backend under test, which the scenarios import by
  that name. Each backend it makes gives each context a fresh schema the
  first time it meets the context. Without a test database the scenarios
  are skipped and the run says so once; `CANTON_REQUIRE_POSTGRES=1` makes
  that a failure.
- The other tests under `test/postgres/` show what only this backend can:
  schema names, installing and migrating the tables, the lock and its
  budget, statement errors and lost connections inside a turn, a lost
  commit reply, the grants, round trips per delivery, a caught-up reader's
  cost whatever the store holds, an author's own SQL storage, and random
  sequences of port operations compared with the memory backend.
- `scripts/test-db.sh start|stop|status` keeps a private cluster for
  these tests in `.test-db/` of this package, on 127.0.0.1, port
  `CANTON_TEST_PGPORT` (54421 by default), with a fresh `canton_test`
  database at each start.
- `flow_chaos` runs copies of canton's reference flow as OS processes
  under a seeded plan of faults, then audits; `flow_bench` and
  `canton_bench` print rough numbers. None of them is a test.
