# Folio verification report

## Persistence mapping experiment

Three consecutive full gates passed after adding native projections, document mappings and named columns. Each run included 12 unit tests and 12 compiler rejection probes. The previous workload suite continued to pass. The hot-key workload and its control each needed one caller redelivery in separate runs. Both recovered with the original ID.

- The same billing scenario ran against a native Gleam context, the memory reference interpreter for both relational and document programs, and both programs on PostgreSQL.
- Each run compared the observable outcome traces of the three in-memory representations across the same 200 seeded schedules. These are repeated seeds, not 600 distinct schedules.
- The relational memory and PostgreSQL audit traces for issuance and payment matched. A fresh program reopened PostgreSQL and replayed the payment.
- A lock barrier forced a title edit and payment to race after loading the old invoice. Both changes survived. The replies matched a valid serial order, the SQL join found the expected paid amount and a trigger confirmed neither update named the amount column.
- Both relational stores rejected an orphan and deletion of a referenced parent, allowed both rows to be created or deleted together, and replayed the deletion. PostgreSQL refused a changed child column type on reopen.
- Native snapshots were branched, a deadline was delivered twice and the receipts and replay checks held.

See [the mapping guide](MAPPINGS.md) for representations and limitations. The timings below are from the earlier write-order experiment. No speed comparison between storage mappings was made.

## Original write-order baseline

Six consecutive full gates passed with the final write ordering. Each run used a fresh socket-only cluster, Gleam 1.19.2, Erlang/OTP 29 and PostgreSQL 17.11 on the same machine. To reproduce a run, execute `./scripts/check` from this package. For six runs use `for i in 1 2 3 4 5 6; do ./scripts/check || break; done`.

### What each baseline gate verified

| Exercise | Observation |
| --- | --- |
| Build and public API | Both packages formatted and compiled with warnings as errors. Nine unit tests passed and nine invalid programs failed for the expected compiler diagnostic. |
| Simulation | 1,000 roster schedules and 100 timer schedules were replayed against fresh memory stores. Roster coverage held and the timer chain produced exactly five updates. |
| Conformance | The same booking, transfer, deferred link and payout scenarios ran on both stores. Selected acceptance and refusal audit traces matched byte for byte. |
| Schema evolution | An additive change retained data. Contract removal and a changed codec were refused on reopen. |
| Multiple runtimes | Two VMs submitted 96 credits with 72 distinct IDs to one account. A third VM reopened the store, verified 72 and confirmed an old receipt survived. |
| Write skew and empty groups | Barriers forced two concurrent decisions before allowing writes. The last worker stayed on duty. One guest won, one was refused, and only the winning notice and expiry became visible. |
| Locks | A protected room blocked closure until the hold committed. A reverse transfer blocked on the first canonical key while the second remained available to a NOWAIT probe. |
| Redelivery and ID collision | Twenty-four concurrent deliveries incremented one counter once. Two payloads racing for the same ID produced one credit and one ID conflict. |
| Timers | A premature delivery failed. Renewal invalidated a fetched ticket. Cancellation removed the pending expiry. |
| Failure isolation | A malformed row blocked its reader. Another key, a duplicate receipt and replay still worked. A paginated pump passed a poisoned item and handled it after repair. |
| Commit failures | A deferred trigger raised five serialization failures for a command and five for a delivery. Both returned Busy. The checks covered state, journal, pending effects and the incoming acknowledgement. |
| Database refusal | Two bad references produced the same typed table result on both backends. All proposed edits and the new deadline disappeared. The incoming message stayed consumed. Valid links could precede their parent in the same turn. |
| Crash and connection loss | A killed BEAM holder freed its queue position. A database session terminated before commit was safely retried. Termination during a paused COMMIT returned Uncertain. Resubmission settled once. |
| Lost reply after success | A payout receiver committed, a separate credit intervened and redelivery returned the original receipt without a second payout. |

The in-memory scheduler models whole turns, abandoned attempts, lost answers, duplicate deliveries and explicit time. It replays schedules within the same program using typed closures. It does not reproduce database internals or export a portable process trace. Real concurrent SQL tests use explicit barriers and inspect lock waiters. The COMMIT test interrupts a deferred trigger. The payout test separately covers the case where a successful commit is already durable.

## Load and timing

Each flood used a 16-connection pool. Sixty-four processes each submitted eight distinct credits sequentially. In the hot case all credited one account. In the spread case each process had its own account. A 65th process made 48 sequential calls to a separate account in the same schema. For each flood the checks verified final balances and a total of 560. The transfer workload used 16 processes making 12 calls each around eight accounts, with 96 distinct requests repeated twice. All eight final balances stayed at 1,000 and exactly 96 successful transfer receipts existed.

| Workload | Observed p95 range in ms |
| --- | ---: |
| One hot key | 55.8–64.0 |
| Independent control during hot load | 1.3–6.5 |
| 64 distinct keys | 49.8–64.4 |
| Independent control during spread load | 30.9–36.1 |
| Overlapping transfers with duplicate IDs | 10.2–13.5 |

The hot key waits outside the pool. With many distinct keys the control still queues behind other work. Control p50 stayed below 0.6 ms in both floods, so measuring only the median would hide that cost. The control sample is small and may finish before the flood. These are short local observations. There is no production latency claim or comparison to a different implementation.

## What changed during testing

An exploratory spread run without per-schema admission produced 402 caller redeliveries and 250.6 ms p95 for 512 requests. A planner change still had 366 redeliveries. Fixed limits of four and two concurrent attempts yielded 90 and five respectively in single exploratory runs. The chosen policy adapts concurrency from conflicts and clean attempts, leaving the database planner alone. These single-run observations guided the design. They are not controlled speedup measurements.

One later ring transfer run reached 769.7 ms p95, near the 750 ms lock timeout. A ring can acquire every source row before any destination is available. The store now sorts disjoint edits before applying them. The lock-order test exercises the specific inversion directly. The timing spike did not recur in the six runs below. Other lock cycles remain possible.

## Raw aggregate measurements

Wall time is for the entire workload, shared by flood and control. Latencies use nearest-rank percentiles in microseconds per logical call, including admission, internal retries and caller redelivery. Busy counts caller redeliveries only. Zero does not imply zero database conflicts. One development run saw a control call return Busy before a successful retry.

| Run | Workload | Calls | Wall ms | p50 µs | p95 µs | p99 µs | Busy |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | hot | 512 | 301 | 32159 | 64042 | 70128 | 0 |
| 1 | hot control | 48 | 301 | 521 | 2683 | 15254 | 0 |
| 1 | spread | 512 | 287 | 30583 | 60102 | 64555 | 0 |
| 1 | spread control | 48 | 287 | 487 | 30925 | 32357 | 0 |
| 1 | transfers | 192 | 85 | 6281 | 11319 | 12285 | 0 |
| 2 | hot | 512 | 290 | 31907 | 57766 | 66031 | 0 |
| 2 | hot control | 48 | 290 | 514 | 4236 | 19352 | 0 |
| 2 | spread | 512 | 310 | 32560 | 64429 | 73498 | 0 |
| 2 | spread control | 48 | 310 | 555 | 35604 | 63137 | 0 |
| 2 | transfers | 192 | 89 | 6513 | 12319 | 13062 | 0 |
| 3 | hot | 512 | 292 | 31999 | 55836 | 66056 | 0 |
| 3 | hot control | 48 | 292 | 521 | 1275 | 4050 | 0 |
| 3 | spread | 512 | 286 | 30728 | 60351 | 65040 | 0 |
| 3 | spread control | 48 | 286 | 486 | 30913 | 65365 | 0 |
| 3 | transfers | 192 | 81 | 6154 | 10461 | 12539 | 0 |
| 4 | hot | 512 | 292 | 32012 | 57398 | 65905 | 0 |
| 4 | hot control | 48 | 292 | 508 | 6521 | 13580 | 0 |
| 4 | spread | 512 | 292 | 30828 | 59685 | 65825 | 0 |
| 4 | spread control | 48 | 292 | 492 | 31532 | 58942 | 0 |
| 4 | transfers | 192 | 81 | 6145 | 10186 | 11880 | 0 |
| 5 | hot | 512 | 296 | 32107 | 61261 | 68516 | 0 |
| 5 | hot control | 48 | 296 | 504 | 4673 | 6667 | 0 |
| 5 | spread | 512 | 327 | 35238 | 61456 | 74337 | 0 |
| 5 | spread control | 48 | 327 | 556 | 36064 | 65481 | 0 |
| 5 | transfers | 192 | 95 | 6929 | 13465 | 20605 | 0 |
| 6 | hot | 512 | 293 | 32085 | 57164 | 65559 | 0 |
| 6 | hot control | 48 | 293 | 562 | 3816 | 7750 | 0 |
| 6 | spread | 512 | 289 | 31167 | 49827 | 90067 | 0 |
| 6 | spread control | 48 | 289 | 485 | 31550 | 32390 | 0 |
| 6 | transfers | 192 | 82 | 5961 | 11166 | 18533 | 0 |

## Scope of the evidence

These runs cover two concurrent BEAM VMs on one host, one PostgreSQL server, small relations, short bursts and controlled failure windows. They leave sustained saturation, real network partitions, power loss, primary failover, mixed deployments, schema drift, retention and larger application schemas unverified. A useful comparison should keep the command mix, database settings, pool size, data volume and hardware fixed, measure idle controls too, and report refused outcomes separately from failed attempts.
