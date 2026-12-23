# Shire examples

[Overview](../README.md) · [Lending tutorial](../TUTORIAL.md) · [Architecture](../DESIGN.md) · [API](../SURFACE.md)

These programs show one thing each. The [energy supplier](../consumers/energy/README.md)
is a whole application: three contexts in packages of their own, on one database.

## Run the examples

From the repository root, use `nix develop` or install the
[development tools](../README.md#work-on-shire). The first four programs
only need the Erlang toolchain. Each checks its result with assertions.

```sh
(cd examples && gleam run -m quickstart)
(cd examples && gleam run -m ids)
(cd examples && gleam run -m announced)
(cd examples && gleam run -m ordered)
```

| Program | Question to follow |
| --- | --- |
| [Warehouse](src/quickstart.gleam) | Why do two submissions with the same ID increase the stock only once? |
| [Typed keys](src/ids.gleam) | How does a book ID prevent a workflow from accidentally using the member ID as its key? |
| [Order announcement](src/announced.gleam) | How can two independent subscribers react to the same event? |
| [Delivery order](src/ordered.gleam) | Which messages must keep their order, and where can the worker pause? |

For the next example, run as a non-root user with PostgreSQL server tools.
The script creates a disposable cluster, applies the migrations and runs
the example against a fresh database. No application database is needed.

```sh
scripts/bench doc_readme
```

Read [the command and its ports](src/loans.gleam), the
[SQL queries](src/loans/sql) and [the calls and assertions](src/doc_readme.gleam)
together. The [tutorial](../TUTORIAL.md) follows each step. Try changing the
repeated `first` submission's ID in a scratch copy and predict the new result before
running it.

## Choose a scenario

The commands in the left column run the group containing the example.
Some modules define a context used by a separate test driver. Calling
those modules directly can skip migration, setup or a simulated fault.

| From the repository root | Code | What to inspect |
| --- | --- | --- |
| `scripts/check turns` | [Bank](src/bank.gleam), [booking](src/booking.gleam), [roster](src/roster.gleam), [billing](src/billing.gleam) | Two rows updated atomically, a fact locked until commit, a predicate over several rows and a maintained total |
| `scripts/check turns` | [Reminders](src/reminders.gleam), [handoff](src/handoff.gleam), [payout](src/payout.gleam) | Deadlines, typed links and a receiver that sees a repeated call after a lost acknowledgment |
| `scripts/check turns` | [New command cases](src/new_case.gleam), [formats](src/formats.gleam), [replies](src/replies.gleam), [upgrades](src/upgrade_safety.gleam) | A retry across a release and the effect of a codec change on queued work |
| `scripts/check turns` | [Recovery](src/recovery.gleam), [network](src/network.gleam) | Continue a restored schema with pending work or resolve an uncertain commit by ID |
| `scripts/check delivery` | [Supervision](src/supervision.gleam), [automatic delivery](src/automatic.gleam), [isolation](src/delivery_isolation.gleam) | How a worker restarts, quarantines a failed item and continues unrelated work |
| `scripts/check delivery` | [Outside service](src/asking.gleam) | How an answer reaches the workflow through a receiver, a webhook or both |
| `scripts/check load` | [Stress](src/stress.gleam), [blocked work](src/blocked_page.gleam), [sustained traffic](src/sustained.gleam) | Separate the busy instance's latency from the delay seen by an unrelated caller |

## Follow a complete application

| Application | Start with the behavior | Inspect the evidence |
| --- | --- | --- |
| [Case desk](../pilot/README.md) | [Manage and escalate](../pilot/src/pilot/casedesk.gleam) share a case row. A revision protects an extended deadline. | `scripts/check pilot` builds the shipment and exercises roles, upgrades and rollback. |
| [Energy supplier](../consumers/energy/README.md) | A [switch of tariff](../consumers/energy/contracts/src/contracts/switch.gleam) waits for two other contexts, a person, an outside service and the first of the month. | `scripts/check energy` runs [eleven households](../consumers/energy/supplier/src/scenarios_postgres.gleam), [races](../consumers/energy/supplier/src/races_postgres.gleam), [crashes](../consumers/energy/supplier/src/crash_postgres.gleam) and an upgrade. |
| [Ledger](../consumers/ledger/FRICTION.md) | [Invoice rules](../consumers/ledger/src/ledger.gleam) share a credit limit. | `scripts/check ledger` exercises the [memory model](../consumers/ledger/src/ledger_memory.gleam) and [database](../consumers/ledger/src/ledger_postgres.gleam). |
| [Reservations](../consumers/reservations/FRICTION.md) | [Orders](../consumers/reservations/src/reservations/orders.gleam) coordinate with inventory across contexts. | `scripts/check reservations` exercises [schedules](../consumers/reservations/src/reservations_memory.gleam) and [PostgreSQL](../consumers/reservations/src/reservations_postgres.gleam). |

See [the failure matrix](../FAILURES.md) for the limits of each experiment.
The [operating guide](../OPERATIONS.md#recovery-checklist) covers the extra
checks required when one participant loses history.
