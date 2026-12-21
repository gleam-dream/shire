# Folio verification report

All evidence here is local: one machine, a disposable
PostgreSQL cluster created by the scripts, reached through its Unix socket
(by TCP on the loopback address only for code generation), and no network
between the BEAM and the database. Nothing here has been measured in a deployment. The first
part is what the gate checks on every run; the second is single runs of the
measurement modules, which are not assertions and vary between runs.

## Repeatable gate evidence

`scripts/check` passes or fails as a whole. It formats and builds the
library, the examples and the pilot with warnings as errors, then runs the
items below in order. The last recorded run, on the machine described under
[measurements](#one-off-measurements), passed in 79 and 82 seconds with warm build
caches, twice in a row; `scripts/qualify` passed in 121 seconds. The gate
grew from about 32 seconds as the adversity modules and both consumers
joined it. The checks of written ports, added since that run, take about 25
seconds more.

| Check | Source | What must hold |
| --- | --- | --- |
| Unit tests | `test/*_test.gleam`: `folio_test`, `mapping_test`, `simulation_test`, `codec_test`, `cells_test`, `delivery_test`, `invariant_test`, `replay_test`, `port_test` | 63 tests on memory stores: duplicate declarations, memory transactions, the journal, stale cells, cross-context use and slots, a table read through a dropped builder (`Mismatch`, nothing recorded), a missing pool, ambiguous writes and lossy codecs, the memory clock, document timers, named-schema rules, an address with no workflow and foreign or duplicate addresses, column bounds, enum codecs and columns, codec wire examples, child cells, delivery outcomes, invariants, seeded simulation replay. |
| Compiler rejections | `scripts/rejections` | 33 invalid client programs fail to compile, each with the expected diagnostic; for the bare key, the declaration result and both children parents the script also requires the exact expected and found types, and five valid twins compile. Among them: a workflow without a port, a port of another command, state, facts, change or backend, a definition opened on the other backend, a declaration's result used as its table without taking the builder, a group or the wrong kind of table as a parent or guard, a codec built directly, and an outlet receiver answering with an engine `Fault`. A builder bound to `_` compiles; a table declared on it is refused at run time with `Mismatch` (`dropped_declaration_test`, `test/dropped_check.gleam`). |
| Replay of refused turns | `test/replay_test.gleam`, `test/replay_check.gleam`, `test/replay_restored.gleam` | In memory and on PostgreSQL (same schema reopened under the same contract), a breach under a cap of 10 replays as `Diverged` once its writer proposes 9 or 12, sends another effect or owes its answer, and as `Reproduced` when unchanged; a broken reference replays as `ReferenceViolated` only for the same proposal. Replay leaves rows, backlog and a connected receiver untouched, and a duplicate returns the recorded outcome. Damaged evidence is `Corrupt("journal")`; records carrying the traces 125af44 wrote replay as `InsufficientEvidence`, audit with their original text and still deduplicate. After `pg_dump` and `pg_restore` the copy replays the same, and `prune_traces` removes the kept proposal. |
| Reopen and additive change | `test/postgres_check.gleam` | A receipt survives reopening; an added table keeps data; the original definition still opens; a table redeclared with another key codec is refused. |
| PostgreSQL unit checks | `test/invariant_check.gleam`, `delivery_check.gleam`, `cells_check.gleam`, `clock_check.gleam`, `dropped_check.gleam`, run by `postgres_check` | Invariant audits match memory; 30 shifts raced by forgetful joins stay within capacity, and a control without the invariant overfills them; delivered deadlines return their answers and refusals; child cells and a capacity race; database time is non-decreasing and an early ticket is refused and stays pending; a table read through a dropped builder is refused with `Mismatch`. |
| Representations | `examples/src/billing.gleam` | Relational and document mappings give the same outcomes over 200 seeded schedules. |
| Simulation | `examples/src/roster.gleam` | 1,000 explored roster schedules keep someone on duty and replay to identical traces. |
| Two VMs | `examples/src/worker.gleam`, `stress.gleam` | Two VMs submit 96 credits with 72 distinct IDs to one account; a third reader verifies 72 and an old receipt. |
| Load shapes | `examples/src/stress.gleam` | Hot-key, spread and transfer floods end with exact balances and receipt counts. Latencies are printed, not asserted. |
| Races and locks | `examples/src/faults.gleam` | Write skew keeps the last person on duty; two empty-group readers yield one winner and, while both wait, nothing is pending, due or future; a protected row blocks a closure; a reverse transfer waits on the first canonical row; a title edit and a payment on one row both survive without updating the amount column. |
| Duplicates | `examples/src/faults.gleam` | 24 concurrent deliveries apply once; two payloads racing for one ID commit one credit and one `ReusedId`. |
| Failure isolation | `examples/src/faults.gleam` | A corrupt row blocks only its readers; delivery passes a poisoned item and handles it after repair. |
| Commit failures | `examples/src/faults.gleam` | Ten forced serialization failures at commit roll back rows, effects, receipts and acknowledgements and end in `Busy`; total pending work, future deadlines included, is zero after the failed submissions and unchanged after the failed delivery. |
| Crash and connection loss | `examples/src/faults.gleam`, `network.gleam` | A killed holder frees its lane; a session killed before commit is retried; a disconnect during COMMIT returns `Uncertain` and the same ID settles once. |
| Conformance | `examples/src/check.gleam` (billing, booking, bank, links, payout) | The same scenarios on memory and PostgreSQL produce equal audit traces; replay reproduces after reopening; a lost payout acknowledgement does not repeat the payout. A cancelled booking hold's expiry is disarmed: memory has nothing ready past its due time and PostgreSQL has no pending work at all. A reference violation leaves no pending work and the linked turn exactly one follow-up. |
| Written ports | `test/port_test.gleam` in memory, `test/port_check.gleam` on PostgreSQL over a pool of one connection; the bank in `examples/src/check.gleam` on both | One scenario of a ported and a mapped workflow in one definition, checked after every save. A recorded turn reproduces, and diverges by its answer, its effects alone and its evolved state alone; another revision, other formats and an unrecorded port give `InsufficientEvidence`. Every failure in DESIGN.md's table gives its own fault, leaves no receipt, claim, pending or application row, and the same message ID is then accepted on the same connection. A port that commits or rolls back early leaves no receipt, claim or pending row, in a submission and in a delivery, and its ticket is still delivered afterwards; its later writes stay. The worker pauses a failing item at the third fault. |
| Deployment | `examples/src/deployment.gleam` | `open` fails before `migrate`; a restricted role opens and serves without DDL; an old handle keeps serving and does not fetch a new workflow's work after an additive migration; a fake newer engine fences open handles and leaves the refused ID unused; renaming a column is refused. |
| Concurrent migrations | `examples/src/migrations.gleam` | Twelve concurrent migrations record each resource once; older and newer releases racing converge; a migration whose DDL fails records nothing and a retry completes it. |
| Migration files | `test/migration_test.gleam`, `scripts/migrations` | The text of each file `folio/migration` writes is held whole; other names, revisions and a step already written are refused. With Cigogne 5.0.6: the first file goes up, down and up, and its down refuses pending work and the receipt of a transaction in flight; a release goes up and down, and behind a long reader fails whole, frees the revision's name and applies later; a reserved word and a 40-byte name work. Installations written by `5e8e15a` and `125af44` gain the columns, indexes and constraints of a new one and keep every row, up and down; `125af44` refuses its adopted installation and serves it again after the down. These checks use SQL, not turns: the engine does not read the files' views yet. |
| Generated queries | `scripts/cluster`, `scripts/migrations` | Squirrel 4.7.0 checks each project against a database its migrations made; no project has a query yet. In a fixture, one query is generated and run, and a stale one is found. |
| Supervision | `examples/src/supervision.gleam` | The admission manager runs under `folio_sup`; killed five times, it restarts and turns resume. |
| Catalog drift | `examples/src/catalog_checks.gleam` | `open` refuses collation, default, identity, uniqueness, index, link, durability and function-shadowing drift and accepts extra indexes. |
| Outlets | `examples/src/handoff.gleam` | An unconnected outlet is `Unbound` and blocks `start`; a receiver that commits and then loses its acknowledgement is called again with the same ID and credits once. |
| Delivery worker | `examples/src/automatic.gleam`, `runtime_checks.gleam` | A killed worker restarts; a corrupt item is quarantined with reason `corrupt`, repaired, resumed and delivered; two workers drain one schema; invalid `poll_ms` is refused; a raising observer neither stops nor restarts the worker; a poisoned item is quarantined while hundreds of new items keep arriving and all others drain. |
| Delivery isolation | `examples/src/delivery_isolation.gleam`, `delivery_pages.gleam` | A raising decoder or key function is quarantined in its own lane; receiver retries, rejections and destination schema changes; the page barrier on repoll and stop; retry delays from the failure; a hung observer over 300 deliveries with `Dropped(n)`; a receiver past its 5 s deadline; a bounded stop; two workers failing one ticket; work renamed during its receiver; a lane killed before it answers. |
| Connection failures | `examples/src/boundary_faults.gleam` | Connection failures and driver exceptions before and during COMMIT. |
| Backup and restore | `examples/src/recovery.gleam` with `pg_dump` and `pg_restore` | The restored database holds exactly the seeded version-one deadline, with the due time and ID its turn recorded; a release with an upgraded codec delivers it; old receipts replay; after `prune_traces`, replay is `TraceExpired` and the old ID still deduplicates; nothing is pending afterwards. |
| Pilot | `pilot/`, pilot section of `scripts/check` | `smoke` in memory and on PostgreSQL; the packaged release migrates as owner and serves, submits and inspects as a role with the grants in [OPERATIONS.md](OPERATIONS.md#database-roles); SIGTERM stops it cleanly. |
| Delivery lanes and faults | `examples/src/lanes.gleam`, `delivery_faults.gleam` | Per-instance lanes keep each instance's order; a busy or disconnected receiver is retried without quarantine, a missing privilege is quarantined, a flaky receiver delivers. |
| README example | `examples/src/doc_readme.gleam` | The README's first example runs on memory and PostgreSQL. |
| Sustained delivery | `examples/src/sustained.gleam`, one two-second window | Every acknowledged credit is in the balances; every acknowledged deadline seed armed one reminder whose own delivery receipt incremented that seed's key once; the count table and the reminder receipts hold no extra key; no submission was abandoned and nothing was quarantined. |
| Adversity | `examples/src/adversity_*.gleam`, see [FAILURES.md](FAILURES.md) | Capacity and hot-key races, deadline races, admission kills, poison, shutdown, slow observers, memory, two VMs, and an immediate PostgreSQL restart under load. Redelivery retries only the faults each scenario expects. |
| Reservations consumer | `consumers/reservations/run.sh` | Memory schedules and a hand-carried handoff whose expired hold reads back `Expired`; on PostgreSQL, two contexts exchange holds through outlets, with lost acknowledgements, compensation and races. |
| Ledger consumer | `consumers/ledger/run.sh` | Memory scenario, a fixed schedule with lost replies, 300 explored schedules; each invoice's saved status and stage are read back after every collection step, on memory and PostgreSQL, beside what the delivery answered; five probes reproduce the API findings, one of them asserting its fix; on PostgreSQL, 48 concurrent issues against one limit give 10 acceptances and 38 typed refusals, a mixed race keeps the open total within the limit, and duplicate IDs behave as specified. The server log shows the serialization failures that arbitrated the races (27 in the last run). |

`scripts/qualify` runs the same gate with three additions:

- a database written by the pre-production commit (`5e8e15a`), grown to a
  million rows and stopped with `pg_ctl -m immediate`, is migrated. Before
  anything is resubmitted, both baseline turns audit with their original
  time, identity, command and outcome and replay, and the one pending item
  keeps the baseline's ID and due time; total pending work is counted before
  delivery and after the drain. Then duplicates return the recorded
  outcomes and the timer chain resumes, and its broken reference audits with
  the trace it recorded and replays as `InsufficientEvidence` (`test/previous.gleam`,
  `scripts/previous_seed.gleam`, `test/upgrade.gleam`);
- a schema written by the commit before claims named their turn (`afa6f21`)
  gains the column in place: its turn audits, replays and deduplicates, its
  instance names no turn until its next one, and its deadline is delivered.
  That older engine then refuses to open or migrate the schema
  (`scripts/layout_seed.gleam`, `scripts/layout_refused.gleam`);
- 100,000 explored roster schedules (`examples/src/qualify.gleam`).

## One-off measurements

Single runs on one machine: Apple M2 Max (12 cores), 32 GB, macOS 27.3,
Gleam 1.19.2, Erlang/OTP 29.1.1, PostgreSQL 17.11 with `initdb` defaults,
Unix socket, `pog` pool of 16 connections. Reproduce with
`scripts/bench overhead` and `scripts/bench sustained`. Expect different
numbers on other hardware and on a network.

### Fixed cost of a turn

`examples/src/overhead.gleam`: one sequential caller, 2,000 calls per round,
after 200 warm-up calls. Each submit is a new instance of the `reminders`
start workflow: it reads one row, writes one row, the instance revision, the
receipt and one pending deadline.

| Round | submit p50 / p95 / p99 µs | submits/s | inspect p50 / p95 / p99 µs | inspects/s |
| ---: | --- | ---: | --- | ---: |
| 1 | 492 / 610 / 704 | 1,979 | 227 / 282 / 350 | 4,258 |
| 2 | 466 / 574 / 680 | 2,083 | 218 / 287 / 346 | 4,548 |
| 3 | 468 / 572 / 679 | 2,068 | 219 / 268 / 333 | 4,601 |
| 4 | 508 / 665 / 1,620 | 1,850 | 221 / 293 / 426 | 4,440 |
| 5 | 472 / 595 / 709 | 2,041 | 217 / 275 / 401 | 4,528 |

That table was measured over declared tables and `runtime.inspect`. The
module now runs the same turn over written ports, and its `read` is the
application's own query. Both forms on one cluster, on a busy machine (load
average 10 to 17), so only the comparison counts:

| p50 µs | declared tables | written ports | written / declared |
| --- | ---: | ---: | ---: |
| submit, runs taken alternately, median of 40 rounds | 781 | 780 | 0.81 to 1.43 per pair, median 1.00 |
| submit, calls taken alternately in one VM, 12 rounds of 2,000 | 651 to 1,498 | 647 to 1,513 | 0.98 to 1.01 per round |
| read, runs taken alternately, median of 40 rounds | 343 | 63 | 0.13 to 0.23 per pair, median 0.18 |

A submit costs the same. A read is cheaper because it is one plain query:
`runtime.inspect` opened a transaction and checked the release.

### Sustained mixed load

`examples/src/sustained.gleam`: six 10-second windows, each running at once
eight writers on one hot key, 24 writers on their own keys, one sequential
control caller on its own key, and four callers submitting deadlines due
10 ms later, all in one VM. One supervised worker delivers the deadlines
(`poll_ms` 20). Callers resubmit on `Busy`. After each window every load
process has exited before memory is sampled.

| Window | turns/s | hot p50 / p95 ms | spread p50 / p95 ms | control p50 / p95 ms | deadlines submitted | backlog after | VM memory MiB |
| ---: | ---: | --- | --- | --- | ---: | ---: | ---: |
| 1 | 4,933 | 45.1 / 106.3 | 5.7 / 13.2 | 5.7 / 13.6 | 9,917 | 7,220 | 61.1 |
| 2 | 5,140 | 44.4 / 91.8 | 5.6 / 11.5 | 5.6 / 11.9 | 9,764 | 14,492 | 61.6 |
| 3 | 3,870 | 58.7 / 133.5 | 7.2 / 18.4 | 7.3 / 18.3 | 8,287 | 20,692 | 61.3 |
| 4 | 3,780 | 58.7 / 159.4 | 7.3 / 20.3 | 7.2 / 20.2 | 8,300 | 27,008 | 59.3 |
| 5 | 5,098 | 45.4 / 74.9 | 5.7 / 9.8 | 5.7 / 10.2 | 9,126 | 34,048 | 62.3 |
| 6 | 3,900 | 57.5 / 150.1 | 7.0 / 19.8 | 7.0 / 20.0 | 8,004 | 40,303 | 61.8 |

Turns per second count submitted turns, not deliveries. Across the run,
callers saw one `Busy`, and no caller gave up.

- **Delivery.** Submissions outran the single worker, so the backlog grew.
  Deadlines submitted minus backlog growth gives about 270, 250, 210, 200,
  210 and 175 deliveries per second in the six windows. After the load
  stopped, the 40,303 remaining deadlines drained within the module's limit
  of 600 checks 100 ms apart, so at least about 650 per second without
  competing load; the run does not record the exact drain time.
- **Unrelated latency.** The control caller never contends on a row, yet
  its latency tracks the spread writers'. That is consistent with every
  transaction for the schema waiting in the same admission lane of at most
  16 attempts. Under pool
  saturation, unrelated work slows with total load.
- **Memory.** VM memory was 52.9 MiB with 106 processes before the run,
  59–62 MiB at every window boundary, and 53.8 MiB with 104 processes at
  the end. Nothing grew from window to window.
- **Correctness.** That run asserted that every acknowledged credit is in
  the balances and that the deadline queue was empty. An empty queue is not
  proof of delivery: a scheduling turn that arms nothing also leaves it
  empty, and the module then passed with no reminder armed. It now also
  reconciles, after the windows, every acknowledged seed with its reminder's
  delivery receipt and a single increment, and reports abandoned
  submissions per caller.

The table above was measured with a worker that delivered one item at a
time. With delivery in concurrent per-instance lanes, a two-window run of
the same module gave:

| Window | turns/s | control p50 / p95 ms | deadlines submitted | backlog after | VM memory MiB |
| ---: | ---: | --- | ---: | ---: | ---: |
| 1 | 3,403 | 7.1 / 22.6 | 4,242 | 3 | 57.3 |
| 2 | 3,351 | 7.2 / 22.8 | 4,848 | 2 | 61.6 |

The worker now keeps up: the backlog stays at a handful of items instead of
growing by about 7,000 a window. Caller turns per second and control
latency are worse, because deliveries now take connections from the same
pool of 16; delivery competes with callers instead of falling behind them.
A three-window run kept 106 processes at every boundary and ended with
104, as before.

### Load shapes printed by the gate

`examples/src/stress.gleam` prints latencies on every gate run. From the
last recorded run (16 connections; 64 processes each submitting eight
credits; a 65th making 48 calls on another account; 16 processes making
overlapping transfers with every request sent twice):

| Workload | Calls | p50 ms | p95 ms | Busy redeliveries |
| --- | ---: | ---: | ---: | ---: |
| One hot key | 512 | 41.9 | 56.6 | 0 |
| Control during hot load | 48 | 0.7 | 27.9 | 1 |
| 64 distinct keys | 512 | 33.8 | 64.5 | 0 |
| Control during spread load | 48 | 0.6 | 34.4 | 0 |
| Overlapping transfers with duplicates | 192 | 7.4 | 12.5 | 0 |

The control sample is small and can finish before the flood. Its median
hides the cost; its p95 shows it.

## History

Two design choices came from earlier single exploratory runs on the 0.1
engine. Without per-schema admission, a spread flood of 512 requests needed
402 caller redeliveries; fixed limits of four and two concurrent attempts
needed 90 and five. The adaptive lane replaced them. A ring of transfers once
reached a p95 near the 750 ms lock timeout, because each transaction could
hold its debit while waiting for the next; edits are now applied in
canonical order, and `faults.gleam` tests that inversion directly. Other
lock cycles remain possible. These were not controlled comparisons.

## Not covered

More than one host, real network latency, network partitions, primary
failover, power loss, production-sized schemas and data, runs longer than a
minute, several delivery workers under sustained load, and any comparison
with another implementation.
