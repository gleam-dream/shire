# What the gate checks, and measurements

For a reviewer who wants the evidence. All of it is local: one machine, a
PostgreSQL cluster that the scripts create and delete, and a Unix socket
between the two. Nothing here was measured in a deployment.

## Reproduce the evidence

Run the [examples](examples/README.md) for individual scenarios. For a
whole check, use the following commands from the repository root with
the [development tools](README.md#work-on-shire).

| Command | Scope |
| --- | --- |
| `scripts/check` | Standard local and PR gate, including real PostgreSQL races and failures |
| `scripts/qualify` | Standard gate plus the large schedule run and extra measurements |
| `scripts/hosts` | Separate Docker exercise with several nodes on one physical host |

The [failure matrix](FAILURES.md) separates tested faults from recovery
scenarios that still need a drill. Keep the number of samples and the
workload alongside every latency comparison.

## The gate

`scripts/check` passes or fails as a whole. It builds everything with warnings
as errors and then runs the checks below in parts, several at a time. Parts
that run together never share a cluster, and inside a part one thing runs after
another, so the test that crashes its server disturbs no other. The load runs
at the end, beside nothing. `scripts/check <part>` runs one part alone, and
`scripts/check 2/4` the share of the second of four machines. CI uses four.

| Check | Source | What must hold |
| --- | --- | --- |
| Unit tests | `test/*_test.gleam` | On memory stores: declarations, codecs, ports, deliveries, the clock, replay, rules over many rows, simulations of one and two contexts and their links. A run that is cut after any commit, or goes on in another simulation, ends as one that was not (`resumption_test`). The text of every migration file is held whole. |
| Compiler rejections | `scripts/rejections` | Invalid programs do not compile, each with the expected message, and corrected twins do. |
| README and guides | `scripts/excerpts`, `examples/src/doc_readme.gleam` | The README runs in memory. The lending tutorial runs on both stores. The excerpt check compares the Gleam and SQL blocks in the README, tutorial, storage and operations guides with their sources. |
| Migration files | `scripts/migrations` | With the real Cigogne: Shire's first file goes up, down and up, and its down refuses receipts, what is known of erased ones, pending work and subscriptions. A release goes up and down; behind a long reader it fails whole and applies later. A release that copies four million rows goes past its limit and changes nothing, and the copy [between two files](OPERATIONS.md#copying-a-large-table) comes through. One receipt of a million is found by its key. |
| Every file says what it does to running code | `test/migration_test.gleam`, `scripts/migrations` | `shire/migration -- check` passes the files of the examples, the pilot and both consumers, and files beside running code that Cigogne then applies. It refuses a file without a reason, a gap or a repeated number, an edited start or down, a hidden rename, a file Cigogne would not read, and an empty folder. |
| Migration templates | `scripts/templates` | Each file that the last release (a tag `v<version>`) writes is the file that the present source writes. There is no release yet, and the gate says so. |
| Generated queries | `scripts/cluster` | Squirrel checks Shire's own queries and each project's against a database that the migrations made. A stale query is found. |
| Both stores agree | `shire/conformance` in `billing.gleam` (`examples/src/`) and both consumers; `check.gleam`, `crew_check`, `lines_check`, `delivery_check` | The same commands leave equal receipts, rows and queued work after each step: 1,400 of billing's schedules, 52 of the ledger, 41 of orders and inventory. The other scenarios give the same outcomes and audits. |
| Both stores agree on steps that nobody chose | `test/both_check.gleam`, `scripts/planted twins` (parts `events` and `unheard`) | Eight rounds of 250 random steps on both: posts with the same or another event under a used key, repeats, refusals, deadlines, old tickets, pauses, resumes, and endings, restarts and discards of a subscription. After each, the outcome, the receipt, the rows and the queue are the same. Three guards are taken out one at a time, and the run finds each. Memory has no quarantine and no operator, so the run changes its queue as the operator changed PostgreSQL's. |
| The comparison itself | `test/conformance_check.gleam` | It finds two columns swapped in `save`, a fact that `load` forgets, a NULL read as 0, a list in another order and a write that touches no row, each at the first step that shows it. It stops at a difference that was not stated, and at a stated one that did not occur. |
| Ports | `test/port_check.gleam`, `unread_check.gleam` | Every way a port can fail, a circle of row locks between two turns, and statements that would end the transaction or change the session. A fact taken from outside the turn passes a serial test and breaks the rule in a concurrent one. |
| A constraint as a refusal | `test/constraint_test.gleam`, `constraint_check.gleam` | A named constraint refuses, with one receipt on both stores, and replays from it. One that is not named, a deferred one and one that `load` breaks stay faults. The second run sees a new snapshot, keeps to the call's limit, and takes none of a worker's ten attempts. A delivery that ends so is consumed, also over a link. |
| Integers | `test/integer_check.gleam` | Both ends of `int8`, `int4` and `int2` are stored exactly, and one past each is refused. `open` refuses a pool without the check. |
| Replay | `test/replay_check.gleam`, `replay_restored.gleam` | A changed decision, effect or state is `Diverged`, and one that cannot be read is `Corrupt`; an unchanged one is `Reproduced`, also on a restored copy. Replay writes nothing and calls no receiver. The comparison names the same turns, and decides none of another number of the rules. |
| Simulation | `roster.gleam`, `handoff.gleam` in `examples/src/`; `ledger_memory`, `reservations_memory` in the consumers | 1,000 explored schedules keep someone on duty and run again to the same trace, and 100 pay every award once. The consumers' rules hold in 300 schedules each, and in 500 of orders and inventory together. In all but `handoff` and the inventory alone a wrong port or decision, planted on purpose, is found. |
| Comparison at size | `test/crowded_check.gleam` | Over 100,000 receipts and 20,000 pending items it reads both tables by an index, and only the receipts it was asked for. Slow items make it longer than a call's limit; a lock ends it at that limit. |
| Limits | `patience`, `blocked_page`, `adversity_vanished` in `examples/src/`; `test/driver_check.gleam`, `idle_check.gleam` | See [FAILURES.md](FAILURES.md). The driver's pool and connection have the shape that Shire knows, and any other raises. |
| Several nodes | `scripts/hosts`, not in the gate | Eight scenarios, each with a control, between containers of one machine: see [FAILURES.md](FAILURES.md#several-nodes). |
| Events | `test/telemetry_check.gleam`, `observed_cost`, `measures` in `examples/src/` | See [FAILURES.md](FAILURES.md). The parts of a call's time are the whole call. 200 items make fewer than ten series of a metric. |
| Links | `test/link_check.gleam` | Between two contexts on PostgreSQL: answers, refusals, `Owe`, faults on either side, a release of the other context, one connection for both, and two deployments with one receiver. |
| Declared deadlines | `test/deadline_test.gleam` | A deadline of another workflow or builder is refused. |
| Times | `test/time_test.gleam`; `clock_check` (part `store`) | A due time with a finer part than a millisecond is rounded up, on both stores, and no deadline is taken before the time asked for. `scripts/rejections` holds that a number is neither a time nor a length. |
| Faults and reasons | `test/fault_test.gleam`; `port_check`, `held_check` (part `store`) | An `Invalid` names the workflow and the part. A reason in the quarantine names the constraint, the code or the part, and nothing that a port or a trigger wrote. |
| Rules that repeat | `test/repeated_test.gleam` | On a checked store a `key`, `decide`, `evolve` or `react` that gives something else the second time is a `Port` fault that names it. A store that does not check goes on. |
| Owed answers | `test/owing_test.gleam`; `reply_check`, `named_check`, `owing_check` (part `obligations`), `reply_wait` | One settlement ends all that an instance owes, and each asker hears of it once: two requests of one desk, one of another deployment, and a caller. Also in a race during which the server stops. See [FAILURES.md](FAILURES.md). |
| Messages over a link | `test/sent_test.gleam`, `sent_check.gleam`, `scripts/planted links` (parts `library`, `obligations` and `planted`) | A message is known by its sender's text: a release that changes the mapping repeats nothing, and another message under a used ID is refused, with its answer. An outlet stays with its first link. `scripts/planted` takes out one guard at a time, and its scenario fails. See [FAILURES.md](FAILURES.md). |
| Listeners | `test/apart_check.gleam`, `behind_check.gleam`, `past_check.gleam`, `standby_check.gleam` (parts `listeners` and `unguarded`) | One that is stopped, slow, failing, on a standby, away at the start or a release ahead holds up nothing else, pauses nothing that can pass, and is named with its reason. One call resumes 1,200 items paused for one reason and leaves the others. A listener is added, sent the past and removed. `scripts/planted` takes out one guard at a time, and its scenario fails. See [FAILURES.md](FAILURES.md). |
| Announced events | `test/event_test.gleam`, `event_check.gleam`, `event_crash.gleam`, `scripts/event_race`, `scripts/planted events` (parts `library`, `events`, `newcomer` and `unheard`); `examples/src/announced.gleam` | Each listener has each event once, under 300 simulated schedules and on PostgreSQL, also one that subscribes late, comes back or is sent the past, and when the sender is restored from before a subscription, also under a running process. The same event queues the same copies on both stores. A link to another address is refused until an operator moves the subscription. The application's role can subscribe and not end. Eighteen guards are taken out one at a time, and the scenario for each fails. See [FAILURES.md](FAILURES.md). |
| What follows a turn | `test/chains_test.gleam`, `chains_check.gleam`, `chains_crash.gleam`, `scripts/planted chains` (parts `library`, `chains` and `unchained`); `examples/src/ordered.gleam` | Messages that keep their order do so with several workers, behind one that is paused, discarded or held back in a copy, and when programs are killed. A chain without an end is paused, over a link too. A sender's receipt says that its delivery was refused. The simulation finds a rule that relies on an order it did not ask for. Twenty-three guards are taken out one at a time, and the scenario for each fails. See [FAILURES.md](FAILURES.md). |
| Erasure | `test/erase_check.gleam` (parts `erasure` and `planted`); `ledger_erasure`, `reservations_erasure` in the consumers | A person is in no table after it, and what is not over is listed and kept: pending work, open requests, requests without an answer and replies not taken. A detached copy has its own. The four rights it needs. One that was ended between two pages is finished by the next call. `scripts/planted` takes out one guard at a time, and its scenario fails. See [FAILURES.md](FAILURES.md). |
| Copies | `test/copy_check.gleam` | Two deployments, a restored database and a detached copy each send under the right IDs. A copy that is not detached sends its original's message. |
| Deployment | `examples/src/deployment.gleam` | The application role's grants suffice, also to compare, and each is needed. An added workflow and table serve beside old code. A newer engine refuses it. |
| Releases and formats | `upgrade_safety`, `release_fence`, `new_case`, `formats`, `replies` in `examples/src/` | See [FAILURES.md](FAILURES.md#releases). |
| Shire's own tables | `examples/src/catalog_checks.gleam` | `open` refuses each kind of change by hand and accepts an extra index. |
| Worker and supervision | `automatic`, `runtime_checks`, `supervision`, `lanes`, `delivery_*` in `examples/src/` | Quarantine, repair and resume; two workers on one schema; order within an instance; restarts. |
| A context's places | `test/admission_test.gleam`, `scripts/planted admission` (parts `library` and `unshared`) | A quarter of the attempts lost keeps a context wide, and half lost narrows it to one. Beside a full queue of callers the worker has every second place, and an attempt after a lost one goes in front. A store's own number of places is the most that its context has. It counts places and no time. |
| A worker's page | `test/page_test.gleam`, `lanes_check.gleam`, `scripts/planted pages` and `lanes` (parts `library`, `lanes`, `unshared` and `unlaned`) | Free lanes take the next items beside a turn that is held, never two of one instance, and what was passed over is next. A stop, a wake, a fault and a look that fails are noticed in a page that does not end. A receiver written by hand is called side by side for items of different names, and for one name one at a time. |
| Outlets | `examples/src/handoff.gleam`, `payout.gleam`, `asking.gleam` | A lost acknowledgement repeats the call, not the effect, over a link and with a receiver written by hand. What an outside service answers is recorded once. |
| Backup | `examples/src/recovery.gleam` with `pg_dump` and `pg_restore` | A restored schema replays its old turn. After a release that upgrades the command's codec it delivers its old deadline, replays that turn, and still knows its old IDs after pruning. |
| Races, crashes and damage | `faults`, `boundary_faults`, `network`, `adversity_*` in `examples/src/` | See [FAILURES.md](FAILURES.md). |
| Load | `stress`, `worker`, one short window of `sustained` in `examples/src/` | Exact balances and receipts, no abandoned call, every deadline delivered once. |
| Pilot | `pilot/` | The packaged program migrates as the owner and serves as the restricted role. A release refuses the older program and its rollback serves it again. SIGTERM stops it cleanly. |
| Rehearsal | `scripts/rehearsal`, `pilot/test/rehearsal.gleam` | Old and new code of the pilot take turns on one database. Unchanged code passes, and each of five changes stops at [its own step](OPERATIONS.md#rehearsing-a-release-in-ci). A release that fails, is killed or is undone leaves the old code serving. |
| Consumers | `consumers/ledger/run.sh`, `consumers/reservations/run.sh` | Two applications on the public API keep their rules under concurrency. Two ports that forget the ledger's credit limit break it in a database without its trigger, and are refused in one with it. Orders and inventory run in two databases, over the links that the simulation runs. |

### What covers a port's mistakes

| Mistake or edge | Both stores compared | On PostgreSQL alone |
| --- | --- | --- |
| Smallest and largest integer, and one past it | `conformance_check` for `int8`, the consumers | `integer_check`, for each type |
| A calculated total past its column | A balance in `billing`. The ledger and the reservations refuse theirs, on both stores | `port_check`, for a sum that the statement computes: `Storage("22003")` |
| A mapping that is wrong, a NULL, the order of rows | `conformance_check` | |
| Custom types | Invoice status and stage in the ledger | `adversity_poison`, for a label that the code does not know |
| A corrupt row | Memory has none | `faults`, `adversity_poison` |
| A write that stops half-way, and rollback | `conformance_check` | `port_check`; `faults`, for a COMMIT that fails |
| A write in `load` | Memory cannot | `port_check`, `constraint_check`: a refusal keeps nothing, unless a query that may lock locked no row, and a turn that accepts keeps it. A checked turn finds each and ends |
| One key twice in a command | Refused by the rules of `orders` | `port_check`, for `port.each` and for a duplicate key: `Constraint(name)` |
| A constraint, named or not | `constraint_check`, the ledger with a port that forgets its limit | `constraint_check`, for a deferred one; the ledger, for plain statements |
| A deadlock, two transfers in opposite directions | Memory has none | `port_check`, `faults` |

`scripts/qualify` runs the same gate and adds:

- what a worker's look for owed replies costs the other context
  (`test/return_cost.gleam`), and what an event and an order cost
  (`test/event_cost.gleam`, `test/order_cost.gleam`);
- 100,000 simulated schedules (`examples/src/qualify.gleam`).

`scripts/release` runs that gate on a clone. Before it, an application outside
the repository uses the source archive: it writes its migration files, applies
them with Cigogne and serves a turn (`scripts/packaged`).

## Measurements

Single runs, not assertions: Apple M2 Max (12 cores), 32 GB, macOS 27.3, Gleam
1.19.2, Erlang/OTP 29.1.1, PostgreSQL 17.11 with the defaults of `initdb`, a
pool of 16 connections. Expect other numbers on other hardware, and more
latency on a network. `scripts/bench overhead` and `scripts/bench sustained`
run them again.

### One turn

One caller, one turn after another. A submit reads one row, writes one, and
records its receipt and one deadline.

| | p50 | |
| --- | ---: | --- |
| Submit | 568 µs (560 to 598) | 1,669 to 1,774 a second, p99 0.6 to 1.0 ms |
| A plain query on the pool | 52 µs (49 to 54) | 18,361 to 19,987 a second |

15 rounds of 2,000 on a quiet machine: the median, and in brackets the rounds'
range.

The limit of a call adds about 10 µs to a submit: 544 µs without it and 561 µs
with it, medians of 16 runs of each in turns, with a median difference of 10 µs
between neighbours, which ranged from -40 to 79. A read is a plain query and
took as long with it as without.

The limit for a silent session added 0.5 to 3.3 µs to a small turn of about
500 µs: four rounds of 10,000 pairs, with and without it in turns, on a quiet
machine. Pairs without a difference were up to 1 µs apart. It is one more value
in the statement that sets the other limits, and it writes no WAL of its own:
739 bytes a turn without it and 743 with it, where runs of one kind ranged from
697 to 779.

### An observer

`examples/src/observed_cost.gleam`: the stores take calls by turns, 800 of each.
A worker's item is the time to deliver 400 due items, divided by 400.

| The observer's handler | Submit p50 µs | Delivery p50 µs | A worker's item µs |
| --- | ---: | ---: | ---: |
| No observer, twice | 634 and 629 | 616 and 610 | 960 and 929 |
| Does nothing | 622 | 614 | 983 |
| Raises | 621 | 613 | 965 |
| Takes 5 ms, always behind | 619 | 615 | 1,012 |
| Hangs | 627 | 616 | 972 |
| Computes without end | 623 | 616 | 960 |
| Is not running | 619 | 613 | 978 |
| Control: takes 5 ms in the caller | 6,182 | 6,616 | |

Because free lanes take new work, a worker's item without an observer takes 632 us
(526–897). It takes 1,294 (1,053–1,611) if one page follows the other: ten runs of
each by turns, at a load average of 12 to 159. Turns and deliveries by hand took
the same in both.

### Mixed load

`examples/src/sustained.gleam`, six windows of 10 seconds: eight writers on one
key, 24 on keys of their own, one caller alone on its key, and four that submit
deadlines due 10 ms later. One worker delivers them.

| Window | turns/s | lone caller p50 / p95 ms | deadlines submitted | backlog after | VM memory MiB |
| ---: | ---: | --- | ---: | ---: | ---: |
| 1 | 4,201 | 6.8 / 15.8 | 9,875 | 5 | 69.8 |
| 2 | 5,505 | 5.2 / 8.4 | 8,359 | 7 | 79.3 |
| 3 | 5,638 | 5.0 / 7.9 | 7,546 | 10 | 83.4 |
| 4 | 5,558 | 5.1 / 8.2 | 7,959 | 7 | 73.5 |
| 5 | 5,691 | 5.0 / 7.5 | 7,488 | 5 | 76.6 |
| 6 | 5,684 | 4.9 / 7.7 | 7,559 | 6 | 82.1 |

The worker keeps up, and memory does not grow from window to window. All 48,786
reminders were delivered once. The first window begins with empty tables, where
unrelated turns share pages. The worker takes its connections from the callers'
pool, and the lone caller waits with everybody else for the context's 16 places.
There were 106 processes at every boundary and 104 at the end.

### Load shapes

`examples/src/stress.gleam` prints these on every run of the gate: 64 processes
with eight credits each, one more caller on another account, and 16 processes
with overlapping transfers, each request sent twice.

| Workload | Calls | p50 ms | p95 ms | Sent again after `Busy` |
| --- | ---: | ---: | ---: | ---: |
| One key | 512 | 35.6 | 72.1 | 0 |
| The other caller, meanwhile | 48 | 0.6 | 13.8 | 0 |
| 64 keys, IDs in order | 512 | 10.4 | 13.5 | 0 |
| The other caller, meanwhile | 48 | 0.6 | 11.5 | 0 |
| 64 keys, random IDs | 512 | 9.2 | 10.7 | 0 |
| The other caller, meanwhile | 48 | 0.6 | 9.3 | 0 |
| Transfers with duplicates | 192 | 7.2 | 12.1 | 0 |

**Read the other caller's p95 with care.** It rests on 48 calls in a tenth to a
third of a second, so it is about the third slowest of them. With the ID alone as
the journal's key, without its [number](DESIGN.md#shires-tables), 64 keys with IDs
in order took 33.8 ms (p50), and the other caller's p95 was 34.4.

### One sender and its listeners

A sender and three listeners on one server, two over `link.forward` and one over
`link.request`. Each outlet has a loop of its own; the control has one loop for
everything that a worker delivers. Two runs of each, by turns, on a machine with
other work:

| | One loop | A loop for each outlet |
| --- | ---: | ---: |
| 4,000 events to one outlet | 4.9 to 5.4 s | 4.8 to 5.3 s |
| 4,000 events to three outlets each | 12.1 to 15.6 s | 8.2 to 8.7 s |
| Connections in use meanwhile, over the sender's pool and three listeners' | 17 | 37 |
| Another caller of the sender meanwhile, p50 / p95 / p99 ms | 0.6 to 1.1 / 2.1 to 4.2 / 3.5 to 7.0 | 0.9 / 4.1 to 4.9 / 8.3 to 9.9 |
| Polls a second of an idle worker, with a poll of 50 ms | 19 | 72 to 76 |

Four runs of each, one after another without a worker, found no difference for
a submit (p50 489 to 636 µs with one loop and 441 to 639 with a loop for each) or
one delivery over a link (1.4 to 1.9 ms, and 1.5 to 2.0 ms).

**An idle worker polls once for each loop.** A poll walks past what waits for
others: beside 20,000 due items of another outlet one took 5 to 9 ms, and beside
200,000 13 to 23 ms, with one loop or several. With many outlets and a long backlog give
the worker a longer `poll_ms`.

With one listener in trouble, what the others got of 100 events sent in 5
seconds (`test/apart_check.gleam`):

| The listener | One loop | A loop for each outlet |
| --- | --- | --- |
| stopped, with 2,000 events waiting | none in 15 s | 100, the last after 30 ms |
| takes 1 s for a turn, with 400 waiting | none in 15 s | 100, the last after 27 ms |
| fails 20 events each time after 2 s | 38 in 15 s, up to 13 s late | 100, the last after 27 to 68 ms |

### Announcing an event

`test/event_cost.gleam`, one run on a machine with other work (load 14 to 18). The
turn writes one row and announces it:

| Listeners | One caller, median / p95 µs | WAL of a turn, bytes | 16 callers, turns/s | One worker copies, events/s | WAL of a copying, bytes |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 656 / 730 | 1,592 | 3,661 | 975 | 1,153 |
| 1 | 657 / 1,015 | 1,590 | 3,284 | 998 | 1,973 |
| 10 | 754 / 991 | 1,594 | 3,311 | 751 | 9,175 |

**A turn that announces nothing pays nothing for events.** Shire without them and
with them ran side by side, each with one caller for 10 s, four times: 845 and
847 µs, 908 and 903, 1,167 and 1,170, 663 and 665, at a load of 20 to 23.

A poll walks past copies that nobody takes: 0.8 ms beside none, 1.5 ms beside 10,000
and 10 ms beside 100,000.

### An order

`test/order_cost.gleam`, one run at a load of 30 to 35. One worker took the three
messages of 500 turns, twice each: 548 and 564 a second without an order, 573 and
536 with one.

A poll looks up each due message that waits for another one:

| Messages that wait for a paused one | A poll of that queue, median |
| ---: | ---: |
| 0 | 0.45 ms |
| 10,000 | 9.9 ms |
| 100,000 | 112 ms |

**A turn and a poll that have none of it pay nothing for it.** Shire without orders
and with them ran by turns, four times each, at a load of 32 to 59. The first run
without them was disturbed and is left out:

| Median, µs | Without | With |
| --- | ---: | ---: |
| `submit` of a turn that sends one message | 589 to 614 | 522 to 667 |
| Its delivery | 603 to 688 | 493 to 656 |
| A poll of an empty queue | 512 to 546 | 505 to 569 |
| A poll of 16 beside 100,000 that are due | 435 to 601 | 452 to 510 |

### Beside a flood

`examples/src/contention.gleam` offers its load at a fixed rate, whatever the
system does, for 3 seconds: a slow system is not offered less. The other caller
sends 100 commands a second to accounts that nobody else uses. Medians of five
or six runs, with the range of the p95; one pool and two ran by turns.

| Load | Store of the load | Other caller p50 / p95 / p99 ms | Served |
| --- | --- | --- | ---: |
| 2,500 commands a second, 64 accounts, IDs in order | the same pool | 0.8 / 1.1 (1.1–1.3) / 1.4 | 2,498 a second |
| | a pool of its own | 0.9 / 1.6 (1.4–2.0) / 2.5 | 2,498 a second |
| The same, random IDs | the same pool | 0.8 / 1.1 (1.0–1.5) / 1.5 | 2,498 a second |
| | a pool of its own | 0.9 / 1.4 (1.3–1.6) / 1.8 | 2,498 a second |
| 6,000 items due at once | the same pool | 0.9 / 3.3 (3.1–4.0) / 4.8 | 4,282 in the window |
| | a pool of its own | 1.0 / 1.7 (1.6–1.8) / 1.9 | 4,312 in the window |
| The same, new installation | the same pool | 1.2 / 7.8 (7.1–8.4) / 8.8 | 2,098 in the window |
| | a pool of its own | 0.9 / 3.4 (1.7–3.9) / 5.6 | 2,162 in the window |

These runs are from before the change that the next section measures. None of
these calls ended `Busy`. The flood lost 0.9% of its attempts to
conflicts with IDs in order, and 0.2% with random ones.

**With the ID alone as the journal's key**, without its
[number](DESIGN.md#shires-tables), the first load, in the same hour, left the other
caller at 38.1 / 43.5 (41–47) / 80.1 ms and
was served 1,537 times a second; 7% of its attempts were lost. On a pool of its
own the other caller had 0.8 / 4.2 (3.7–5.7) / 16.6 ms, and still lost 17% of its
attempts, because its own IDs sorted next to the flood's.

On a new installation, commands and deliveries share the few pages that
the index has. With two pools the other caller lost 10% of its attempts there,
and 5% with the ID alone, whose p95 was 1.6 ms (1.5–3.7).

300 callers a second and 4,000 due items, all of one account:

| Store of the worker | Those callers p50 / p95 / p99 ms | Their attempts lost | Delivered in the window |
| --- | --- | ---: | ---: |
| the same pool | 0.9 / 1.4 (1.3–1.5) / 1.9 | 0% | 2,410 |
| a pool of its own | 11.9 / 238 (63–375) / 309 | 21% | 2,276 |

### More commands than a context serves

A second node offers commands at a fixed rate for 5 s, with a worker beside them
whose items go to another context. The generator is no part of this repository.
On the left of each arrow a conflict halves the places and all wait in one queue. On
the right [places are kept while they bring more than they
lose](DESIGN.md#admission-and-retries), and the worker has a queue of its own, as
Shire does it. Three pairs by turns, medians, at a load average of 12 to 34 that
other programs made:

| Keys of the rows, commands offered a second | Served a second | p95 of those, ms | Items of the worker a second | Places, on average |
| --- | --- | --- | --- | --- |
| Sorted by arrival, 2,000 | 807 → 1,038 | 504 → 387 | 3.1 → 186 | 1.2 → 15.6 |
| Spread, 3,500 | 1,379 → 1,656 | 261 → 204 | 4.4 → 164 | 2.1 → 15.6 |
| One row for all, 1,500 | 792 → 596 | 508 → 511 | 3.9 → 193 | 1.1 → 5.0 |

What was not served got `Busy`, 95% of it within 21 ms. **This costs
commands that all write one row**, when a worker runs beside them: its
clean turns keep more places open than such a row can use. Without a worker, at
3,000 a second, ten pairs gave 791 and 718. The ratio of a pair was 0.98 in the median and between 0.58 and 1.44, but for one of 0.05 in
which the machine stood still (load 52). In the five pairs at a load of 15 or less
it was 0.82: expect to lose about a sixth.

### More places for a context

64 callers, each with one command after the other, for 4 seconds: a deposit to one of
many accounts. PostgreSQL and the client were in containers on the machine above with
six cores each, and the database was in memory, with a wait at each flush of the WAL
instead of a disk. The pool had 64 connections in every run. Medians of three runs,
the three numbers by turns, at a load average of 4 to 9:

| `at_most` | A COMMIT of 1.8 ms: commands/s | attempts each | A COMMIT of 5.8 ms: commands/s | attempts each |
| ---: | ---: | ---: | ---: | ---: |
| 16 | 4,221 | 1.06 | 2,083 | 1.28 |
| 32 | 5,072 | 1.14 | 3,254 | 1.32 |
| 64 | 4,980 | 1.27 | 3,275 | 1.42 |

The accounts were spread, and the tables new. The number was changed in the source
for these runs, before `runtime.places` was there. The generator is no part of
the gate.

### Beside one slow item

How late unrelated items of the same loop were, in ms: medians of the runs, with
the range of the p95. `examples/src/blocked_page.gleam`, one item due every 50
ms for 6 to 9 s, a poll of 20 ms. The two ways took turns, ten runs of
the first and nine of the second, at a load average of 5 to 28 on 12 cores that other programs
used too:

| In the way | One page after the other: p50 / p95 / most | Free lanes go on: p50 / p95 / most |
| --- | --- | --- |
| A held lock | 2,172 / 3,678 (3,660–3,713) / 3,812 | 15 / 23 (22–28) / 26 |
| A conflict in every attempt | 16 / 29 (25–63) / 52 | 15 / 25 (20–26) / 29 |
| Attempts of 1 s that end in a conflict | 2,108 / 4,812 (4,780–4,933) / 5,060 | 15 / 24 (22–28) / 26 |
| A turn of 4 s that first ends in a conflict | 3,549 / 7,612 (7,597–7,624) / 8,024 | 15 / 24 (22–44) / 38 |

The most of all those nine runs was 183 ms. In them no unrelated item lost more
than one attempt.

In these runs an item had five attempts, and now it has ten. Turns of many
instances side by side meet conflicts too, and five were too few for them: of
the 480 items of `examples/src/lanes.gleam` 19 to 46 were postponed in 17 runs,
and in 15 of them no instance was without one. With ten attempts it was none to
two in six runs. One run each of `blocked_page` with five and with ten had the
same p95, 22 to 24 ms.

### Behind the backlog of one instance

One instance has 1,000 due items, and one item of another instance is due after
them. How long that one waited:

| The instance in front | `poll` | One page after the other | Free lanes go on, looking through the backlog |
| --- | ---: | ---: | ---: |
| Each turn takes 1 s | 1 s | 997 s | 0.07–0.10 s |
| | 100 ms | 997 s | 0.09–0.16 s |
| Each attempt meets a conflict, for the 5 s of a turn | 1 s | 415 s | 0.08–0.11 s |
| | 100 ms | 414 s | 0.08–0.12 s |

One run each of the first, which ended at a load average of 14 to 42, and three of
the second, at 65 to 87. It took 64 to 66 queries. While the instance in front stays busy, the
worker sends 55 queries a second with a `poll` of 1 s, 372 with 100 ms and 879 with
10 ms. One page after the other sends 1 and 10 with the first two.

With turns that take no time and a `poll` of 100 ms, 3,000 items of one instance
and 501 of others after them were done at 1,025 a second (477–1,206) and
1,078 (763–1,339). These are six runs of each by turns, at a load of 16 to 33,
with 250 to 292 queries and 1,240 to 1,661.

The worker of these runs went through its queue in another way than today's, which
owns a process for each delivery and remembers for each instance where it passed
over an item. The two took turns on one machine that other programs used too. One
item of an instance that failed behind the backlog of a busy one waited 13.9 s with
the first and 1.2 s with the second. Deliveries a second, medians:

| Queue | The worker above | Today's |
| --- | ---: | ---: |
| Items of many instances | 3,625 | 4,734 |
| Items of 20 instances | 3,703 | 4,037 |
| Items of one instance | 925 | 937 |

The runs of one kind scatter by more than the last two differences. When 14 instances
each have items with 1,500 of a slow one between them, a page looks 641 to 660
times for all of them. One pass through that queue has 468 looks.

### What the journal's key costs

One caller, one small command after the other, on ten million receipts: 30
rounds, in each of them 3,000 commands right after a checkpoint and 3,000 later,
for each of three builds. The load average was 1.8 to 3.8. Ratios are by round,
with the 95% interval of the median:

| Build | p50 ms | p50 | p95 | Commands a second | WAL a turn, bytes |
| --- | ---: | --- | --- | --- | ---: |
| Without erasure, the ID alone as the key | 0.503 | 1 | 1 | 1 | 1,150 |
| With erasure, the ID alone as the key | 0.517 | 1.03 (1.02–1.03) | 1.03 (1.01–1.03) | 0.97 (0.97–0.98) | 1,046 |
| With erasure and the number in the key | 0.540 | 1.08 (1.07–1.09) | 1.08 (1.06–1.08) | 0.92 (0.91–0.93) | 1,476 |

The number alone cost 1.05 (1.04–1.06) at the p50. The same build against itself
gave 1.00. Right after a checkpoint, when each page is written whole, a turn
wrote 1,740 bytes of WAL instead of 1,090, because its receipts go to 256 parts
of the index.

Turns that owe an answer and turns that settle one, 1,250 a second each and for
different instances, lost 1% of their attempts, as many as plain turns. The
other caller's p95 was 1.0 ms in both cases.

## Not covered

Hosts of their own, a real network, clocks that drift or step, power loss,
schemas of production size, runs longer than a minute, several workers under
sustained load, and more commands than a context serves for longer than a few
seconds. Containers of one machine share its kernel, its clock and its disk.
[benchmarks](benchmarks/README.md) compares Shire with Commanded and with SQL by
hand, on one laptop.
