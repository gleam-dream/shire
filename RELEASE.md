# Status, and what 1.0 needs

For the owner. **Shire is not ready for 1.0.** The evidence so far is local
([RESULTS.md](RESULTS.md)); no part has run in a real deployment.

| Area | Works locally | Missing |
| --- | --- | --- |
| Contexts, workflows and ports | Yes | The open points in [PROPOSALS.md](PROPOSALS.md) and in the consumers' reports |
| Transactions and concurrency | Yes. Nodes that are killed, cut off or replaced, clocks that differ, and a failover, [in containers of one machine](FAILURES.md#several-nodes) | The same on hosts of their own and over a real network |
| Migrations and releases | Yes, up and down, and old and new code in turns on one database | A release under real traffic. A release that raises the revision interrupts service. An [upgrade of Shire's own tables](OPERATIONS.md#another-version-of-shire): there has been none. |
| Delivery and outlets | Yes | Several workers on several hosts under sustained load. Two deployments of one context that send to one receiver. |
| Operations | Backlog, quarantine, resume, pruning, erasure, events, and a host that vanishes in a turn | Metrics and alerts in a real deployment |
| Changed message formats | A new case at each release, and one other step for each codec, always with a new revision | A third form of a codec that is no list of cases |
| Backup and restore | One schema with pending work | Production size, and recovery to a point in time |
| Pilot | Packaged, under a restricted role | A deployment |
| Public surface | Thirteen modules; [SURFACE.md](SURFACE.md) has the decisions | A freeze at a published 1.0. A new variant of `Fault` is then a major change. |
| Packaging | `scripts/release` builds everything twice, compares, uses the source archive from an application outside the repository, and qualifies a clone | A Hex package. A build without access to Hex. |

`scripts/release` works on a committed `main` branch and publishes nothing. Its Git bundle can differ in bytes between clones; compare its refs.

A release is a tag `v<version>`, such as `v1.0.0`, on its commit in
`main`. There is none yet. From the first one on, the gate compares every
migration file that Shire writes with the one that the last release writes, and
fails if one changed (`scripts/templates`).

## Recovery work before rollout

A passing local gate covers the scenarios in [RESULTS.md](RESULTS.md).
The [additional recovery cases](FAILURES.md#what-still-needs-a-recovery-drill)
need regressions and a tested recovery procedure. In particular, an operator
cannot infer the original destination from an outlet name after a move.
Validate deployment identity, delivery history and ordering, and check
open obligations on both sides before erasure. See the
[operating procedure](OPERATIONS.md#recovery-checklist).

## Before 1.0

In the code:

1. Fix or accept the consumers' open findings.
2. Decide whether and when to publish on Hex.
3. Propose to `pg_types` the check of integer sizes that Shire installs in the
   driver. It holds for every `pog` pool on the node.
4. Accept or change what is cheap to change only before a release: the journal's
   [key](DESIGN.md#shires-tables), which costs a small turn about 5%, and the
   [digest of an erased ID](OPERATIONS.md#erasing-a-person), which a guess at the
   ID can confirm.

In a deployment:

1. Latency and delivery at production pool sizes, over a network, with
   production volumes.
2. A failover of a managed PostgreSQL, with its own fencing of the old server,
   its change of address and its delays, and callers that settle `Uncertain`.
3. A release and a rollback under traffic.
4. Several workers on several hosts, and operators who repair a quarantine.
5. A restore with pending work at real size.
6. Months of growth of `shire_journal` and `shire_instances`, and the cost of
   pruning them and of an erasure.
7. A pilot that shadows a real application with its external effects off, before
   it takes traffic.
