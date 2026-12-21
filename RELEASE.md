# Folio production track

Folio is not ready for a 1.0 release. This page records the status of each
area, the evidence it rests on, and what is still missing. Local evidence
comes from `scripts/check` and `scripts/qualify` on a disposable PostgreSQL
cluster, and from `scripts/bench` runs on one machine
([RESULTS.md](RESULTS.md)). No area has been verified in a real deployment.

A code milestone needs the consumers to compile and the local gate to pass.
A release also needs deployment evidence. The scripts never publish anything
or touch a live environment.

## Status by area

| Area | Status | Evidence | Missing |
| --- | --- | --- | --- |
| Context and workflow construction | Partial | `folio/context`, `folio/workflow`, `folio/storage`, `folio/data`, `folio/runtime`; declarations register themselves and `context.build` refuses an address with no workflow; `examples/src/reminders.gleam`; both consumers; 24 compiler rejections and four valid twins in `scripts/rejections` | An effect target from another definition, or a table or address declared on a builder that was then dropped, is still checked per turn (`Mismatch`), not at build. Open ledger findings 3, 4, 6, 7, 9, 12 ([FRICTION.md](consumers/ledger/FRICTION.md)). |
| Typed storage and mappings | Partial | `folio/columns` (`text`, `integer`, `boolean`, `enum`), `storage.records`, `storage.children`, table kinds in the type, `storage.value`, `storage.rows`, `storage.document`; `examples/src/billing.gleam`, `test/mapping_test.gleam`, the ledger consumer | Nullable, numeric and time columns; grandchild tables; filtered reads and aggregates ([PROPOSALS.md](PROPOSALS.md) P2); changing an installed table. |
| Transaction engine | Done locally | `internal/postgres.gleam`, `internal/sql.gleam`, `internal/memory.gleam`, `folio_admission.erl`; `examples/src/faults.gleam`, `stress.gleam`, `worker.gleam`, `bank.gleam`, `booking.gleam`, `roster.gleam`, `links.gleam`, `payout.gleam`, `network.gleam`; ledger concurrency checks | Evidence across hosts, with network latency, and through a database failover. |
| Migrations and deployment | Done for additive change | `runtime.migrate`, `runtime.open`, the engine fence in `internal/sql.gleam`; `examples/src/deployment.gleam`, `migrations.gleam`, `catalog_checks.gleam`; `test/upgrade.gleam` from the 0.1 baseline after an abrupt stop (`scripts/qualify`) | Removing or reshaping tables, data migrations, a diagnostic for `SchemaChanged`, a rolling deploy under real traffic. |
| Supervised delivery | Done locally | `runtime.start`, `supervised`, `stop`, `folio_poller.erl`, `folio_app.erl`; delivery in concurrent per-instance lanes; `examples/src/automatic.gleam`, `runtime_checks.gleam`, `supervision.gleam`, `lanes.gleam`, `sustained.gleam`; pilot `serve` with SIGTERM in `scripts/check` | Several pollers on several hosts under sustained load; a separate pool or budget so delivery does not slow callers. |
| Reliable integration | Partial | `workflow.outlet`, `workflow.publish`, `runtime.connect`; `examples/src/handoff.gleam`, `payout.gleam` | No deadline cancellation across instances (P4); outlets only on PostgreSQL. |
| Operations | Partial | `runtime.backlog`, `quarantined`, `resume`, `now`, `prune_traces`, worker events; turns stamped with database time (`test/clock_check.gleam`); `examples/src/automatic.gleam`, `recovery.gleam` | Telemetry integration and attempt counts (P5); receipt and instance retention; erasure; operator tooling for quarantined payloads; a per-instance monotonic time check (time follows the database server's clock). |
| Version upgrade | Partial | `codec.initial`, `codec.upgrade`; `examples/src/recovery.gleam` (restore under an upgraded codec); `test/upgrade.gleam` | A third revision of a codec; answer, refusal and table codecs under upgrade are untested. |
| Backup and restore | Done locally | `pg_dump` and `pg_restore` of the `recovery` schema in `scripts/check` | A restore drill on production-sized data and point-in-time recovery. |
| Qualification | Partial | `scripts/check`, `scripts/qualify` (100,000 simulated roster schedules, a million-row upgrade), `scripts/bench` | Multi-host races, network partitions, primary failover, power loss, large schemas, long runs. |
| Pilot | Partial | `pilot/` builds, runs `smoke` and is packaged and run under a restricted role in `scripts/check` | Deployment; shadow traffic with external effects disabled; recovery and ownership drills. |
| Context invariants | Done locally | `context.invariant`, `storage.by_key`, `storage.by_group`; `test/invariant_test.gleam`, `test/invariant_check.gleam` (a race with a control run without the invariant); the ledger's `credit_limit` with a forgetful `reopen` workflow as negative control | A typed violation with detail. |
| Public API surface | Done locally | Ten public modules: `codec`, `columns`, `context`, `data`, `error`, `migration`, `runtime`, `simulation`, `storage`, `workflow`. The `folio` module is gone, the engine is under `folio/internal`, and no public module has an `@internal` function; [SURFACE.md](SURFACE.md) records the ten decisions; `gleam docs build` lists only these modules | Gleam cannot stop another package importing `folio/internal/*`; those modules are outside the contract. Freezing the surface at a published 1.0. |
| Packaging | Partial | `scripts/release` releases only when HEAD is `production`, and pins HEAD, `production`, `baseline` and the checkpoint tags before building. It builds the source archive, API docs, pilot shipment and Git bundle (packed single-threaded) twice from clean in a staging directory and requires identical SHA256SUMS, requires the bundle to list exactly the pinned refs, clones the bundle, checks out the pinned commit and runs `scripts/qualify` there, and only then replaces the previous release, which a failed run leaves in place. Two independent runs from one clone gave identical checksums for all four artifacts | A license; a Hex package; publication. The bundle's bytes depend on the repository's packs: a bundle of the same refs made in another clone can differ, so outside one repository compare its refs and `git bundle verify`, not its checksum. Dependency resolution still needs Hex during the build; a build host with prepared caches is untested. |

## What a 1.0 still needs

From the code:

1. The open ledger and reservations findings fixed or accepted on the
   decided surface.
2. A license and a publication channel.
3. A diagnostic that says which resource caused `SchemaChanged`.
4. Retention for receipts and instance rows, and a stated erasure story.

From a real deployment only:

1. Turn latency and delivery throughput at production pool sizes, over a
   network, with production data volumes. Every number so far is from one
   machine over a local socket.
2. Behaviour through a managed PostgreSQL failover and connection loss
   during commit, with `Uncertain` reconciliation by real callers.
3. A rolling deploy and a rollback under traffic, including the lock impact
   of migrations on a live schema.
4. Several delivery workers on several hosts, and the quarantine and repair
   procedure run by operators.
5. A backup and restore drill with pending work at real volume.
6. Growth of `folio_journal` and `folio_instances` over months, and the cost
   of `prune_traces` at that size.
7. A pilot that shadows a real application with external effects disabled,
   then confirms recovery and ownership before taking traffic.
