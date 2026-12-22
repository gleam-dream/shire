# Status, and what 1.0 needs

For the owner. **Folio is not ready for 1.0.** The evidence so far is local
([RESULTS.md](RESULTS.md)); no part has run in a real deployment.

| Area | Works locally | Missing |
| --- | --- | --- |
| Contexts, workflows and ports | Yes | The open points in [PROPOSALS.md](PROPOSALS.md) and in the consumers' reports |
| Transactions and concurrency | Yes | Evidence across hosts, over a network and through a failover |
| Migrations and releases | Yes, up and down, and from 0.1 | A release under real traffic. A release that raises the revision interrupts service. |
| Delivery and outlets | Yes | Several workers on several hosts under sustained load. Outlets in memory. |
| Operations | Backlog, quarantine, resume, pruning, events | Telemetry integration, attempt counts, a `SchemaChanged` that says what differs, removing old receipts and instances, erasure |
| Changed message formats | One step for a command | A third form of a codec. An upgrade of an answer or a refusal is not tested. |
| Backup and restore | One schema with pending work | Production size, and recovery to a point in time |
| Pilot | Packaged, under a restricted role | A deployment |
| Public surface | Eight modules; [SURFACE.md](SURFACE.md) has the decisions | A freeze at a published 1.0. A new variant of `Fault` is then a major change. |
| Packaging | `scripts/release` builds everything twice, compares, uses the source archive from an application outside the repository, and qualifies a clone | A licence and a Hex package. A build without access to Hex. |

`scripts/release` works on a committed `production` branch and publishes
nothing. Its Git bundle can differ in bytes between clones; compare its refs.

A release is a tag `v<version>`, such as `v1.0.0`, on its commit in
`production`. There is none yet. From the first one on, the gate compares every
migration file that Folio writes with the one that the last release writes, and
fails if one changed (`scripts/templates`).

## Before 1.0

In the code:

1. Fix or accept the consumers' open findings.
2. Choose a licence and a way to publish.
3. Say which part differs on `SchemaChanged`.
4. Decide how old receipts and instances are removed, and how data is erased.

In a deployment:

1. Latency and delivery at production pool sizes, over a network, with
   production volumes.
2. A failover of a managed PostgreSQL, and callers that settle `Uncertain`.
3. A release and a rollback under traffic.
4. Several workers on several hosts, and operators who repair a quarantine.
5. A restore with pending work at real size.
6. Months of growth of `folio_journal` and `folio_instances`, and the cost of
   pruning them.
7. A pilot that shadows a real application with its external effects off, before
   it takes traffic.
