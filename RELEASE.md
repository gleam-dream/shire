# Folio production track

The local baseline branch is the unmodified 0.1 experiment. Work on production is incremental. A code milestone requires the consumer to compile and the disposable PostgreSQL gate to pass. A release additionally needs deployment evidence. Never publish or operate a live environment from the verification script.

| Work | Acceptance test | Status |
| --- | --- | --- |
| Context and workflow construction | External consumer builds a typed two-workflow context, exercises memory and PostgreSQL, rejects invalid clients | In progress |
| Migrations | Explicit install, runtime open with restricted privileges, drift detection, version compatibility tests | Planned |
| Supervised runtime | Deliver queued work and deadlines after process loss, bound retries and drain on stop | Planned |
| Reliable integration | Cross-context handoff, crash after receiver success, retry and quarantine | Planned |
| Operations | Inspect backlog and receipts, separate trace retention, instrument outcomes and worker health | Planned |
| Upgrade | Read old messages and replies after change, safely refuse incompatible workers | Planned |
| Qualification | Automated adversarial tests, multi-VM races, restore exercises, sustained representative load | Planned |
| Pilot and release | Shadow a real application with external effects disabled, confirm recovery and ownership before enabling traffic | Requires deployment evidence |

Scope is the four-part public API, the existing transaction engine, its memory and PostgreSQL interpreters, tests, example consumers, local release scripts and documentation. Keep the existing consumer suite working during migration. Re-run scripts/check after each integrated change. Record evidence here and separate local qualification from live service validation.
