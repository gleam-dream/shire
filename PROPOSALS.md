# Proposals under evaluation

Design changes that would alter the public API or the turn pipeline. Each
needs a prototype, conformance on both backends and a consumer rewrite before
it lands. Evidence comes from `consumers/ledger/FRICTION.md`.

## P1. Context invariants: a rule over shared rows declared once

**Status: implemented.** `context.invariant(builder, name:, over:, holds:,
guards:)` with `storage.by_key(table)` and `storage.by_group(groups)`; a
breach returns `folio.InvariantViolation(name)` (a new outcome beside
`ReferenceViolation`; the journal tag is `invariant`). Build rejects
`Unguarded`, `UndeclaredGuard` and `GuardFormat`. See DESIGN.md, "Context
invariants". The ledger declares `credit_limit` and keeps a forgetful
`reopen` workflow as the negative control.

**Problem.** The ledger's credit limit holds only because every workflow that
raises an account's open total reads the account's whole invoice group in its
own loader. A new workflow that forgets compiles, passes serial tests and
breaks the limit. Nothing ties a rule to the rows it constrains.

**Proposal.** A rooted context declares an invariant once, with the rows that
can break it:

```gleam
context.invariant(
  builder,
  name: "credit_limit",
  over: fn(account: k) -> data.Read(a),   // what to read for one root
  holds: fn(a) -> Bool,                    // pure check
  guards: [guard.key(accounts), guard.group(invoices)],
)
```

`guard.key(t)`: the row's key is the root. `guard.group(g)`: the row's group
is the root. After a turn's decision, before commit, the runtime collects the
distinct roots of every edit on a guarded table, evaluates `over(root)` on the
turn's own post-write state in the same transaction, and checks `holds`.

- **Breach** is a durable outcome, like a foreign-key refusal: domain edits
  and effects are discarded, the receipt records `Violated(name)`, incoming
  work is consumed. It is not a fault and not retried.
- **Concurrency.** The invariant read runs inside the serializable
  transaction after the writes, so two turns that each pass alone but break
  the rule together conflict and one retries against the other's commit.
- **Any workflow kind.** Roots come from the edited rows, not from the
  workflow's key, so `apart` workflows and cross-root writes are covered.
- **Cost.** One extra read per distinct root per turn that touches a guarded
  table; zero for other turns.
- **Replay.** Invariant observations join the turn's trace, so a recorded
  breach or pass is reproduced from recorded facts.

**Remaining risk.** A table left out of `guards` is unchecked. That mistake is
now in one declaration, next to the rule, instead of in every writer.
Deriving guards from the read's observed queries would remove it but needs a
symbolic evaluation of the read; rejected for now.

**Open questions.** Memory interpreter needs post-edit lookup within a turn;
outcome type gains `Violated(String)` (or generalises `ReferenceViolation`
to `Violated(constraint)`).

## P2. Filtered reads and aggregates

**Problem.** The read language has point, whole group and count. A real
ledger's open total reads every invoice ever issued; `at_most` turns growth
into a permanent `ReadLimit` fault.

**Proposal.** On records tables only, with named typed columns:
`data.where(groups, column, equals)` (an indexed partial range) and
`data.sum(table, column)` (an observed aggregate). Both are predicate reads
PostgreSQL's serializable isolation protects; memory evaluates them directly;
the journal records the predicate and its result. Needs a declared index per
filtered column.

## P3. Deliveries return their outcome

**Status: implemented.** `runtime.deliver` returns
`Ok(#(store, runtime.Recorded(workflow, outcome)))` with `outcome` a
`runtime.Outcome(String, String)` of the recorded answer or refusal text; a
redelivery returns the outcome recorded first. `runtime.audit_delivery(store,
id)` takes the work ID rather than a ticket, because a ticket is tied to
one open store and the ID is what worker events, quarantine listings and
logs carry. `Audit` holds the same `Recorded` value, and the worker's
`Processed` event and the simulator's `Answer`, `Tentative` and `Delivered`
carry it too. See DESIGN.md, "Delivery".

`runtime.deliver` returns `Ok(store)` whether the target accepted or refused,
and `audit` cannot find a delivery. Return the outcome as recorded text with
the destination, and add `audit_delivery(store, ticket)`.

## P4. Cross-instance deadline cancellation

A deadline slot belongs to the instance that armed it; `disarm` from another
workflow silently does nothing. Proposal: `workflow.disarm_at(address,
command, slot)`, owner computed from the target's key, validated at build.

## P5. Smaller ergonomics

- `react` receives the command (ids no longer copied into every change type).
- Delivery-only addresses that `submit` refuses.
- Effect targets checked at build rather than faulting every turn. Done
  for this context's addresses: declaring one registers it, and
  `context.build` refuses one with no workflow (`Undefined`). An address of
  another definition still faults per turn.
- Per-variant loads within one endpoint.
- Attempt counts in runtime events.

## P6. Turn time cannot run backwards on an instance

**Status: implemented, second option.** The PostgreSQL store stamps each
turn with the database clock (Unix milliseconds), read in the transaction
prelude with the engine fence; submit, ready and deliver take no time, and taking work before its due time is `TooEarly` inside the turn.
A memory store keeps an explicit clock that starts at 0 and moves only
forward with `runtime.at`; an earlier time is
`Invalid("time")`. `runtime.now` reads either store's clock, outlet
receivers get the database time, and the simulator sets the memory clock
per frame. No engine change. See DESIGN.md, "Time", and OPERATIONS.md,
"Time". Not done: a per-instance monotonic check, so a database clock
step or a failover to a host with another clock still moves time.

Evidence: `consumers/reservations/src/reservations_probes.gleam`. The caller
supplies `now`, so a turn at `now=99` is accepted after one at `now=150` on
the same instance. A rule that frees capacity once `now >= expires_at` would
then admit a second hold and oversubscribe; the consumer had to base the rule
on stored status instead. Outlet receivers also inherit the sender's clock.

Options: refuse a `now` earlier than the instance's last turn (needs the last
time on `folio_instances`, an engine change that fences older handles), or
let the PostgreSQL store stamp the time and keep explicit time only in
memory. Either is a behaviour change every consumer sees.

## P7. Two-context protocols without hand-built replies

Evidence: `consumers/reservations/FRICTION.md` findings 1 and 2.

- Outlets cannot be delivered in memory and `simulation` schedules one
  store, so a protocol between two contexts has no deterministic test. A
  memory link and a multi-store schedule (transmit, lose acknowledgement,
  reorder) would give one.
- A refusal cannot publish effects and there is no reply path, so a receiver
  submits twice, non-atomically, under a hand-built reply ID. A request
  outlet whose typed answer is submitted back in the transaction that
  consumes the request would remove that.

## P8. Writable child sets and collection codecs

**Status: implemented.** `codec.list(item)`, `codec.option(item)` and
`codec.variants(cases, encode)` with `codec.variant`, `codec.constant`,
`codec.case_of` and `codec.tag`; formats `list.<item>`, `option.<item>`
and `variants.<JSON array of [tag, payload format]>`. `data.cells(table)`
reads a group as writable cells, `data.entries` gives its rows,
`data.upsert` writes only changed or new rows and `data.delete` removes
one; no engine change. See MAPPINGS.md, "Writable child sets" and "Keyed
values". Both consumers were rewritten: ledger 41 lines shorter,
reservations 132 lines shorter and without the `panic`. Not done: a
build-time self-test of codecs on sample values, and a bounded variant of
`data.cells`.

Evidence: `consumers/reservations/FRICTION.md` findings 5 and 6, ledger
finding 5. Writing a dynamic set of child rows needs a hand traversal and a
`panic` for an unloaded row; a group read that returns writable cells would
remove both. `codec.list`, `codec.option` and a variant builder would remove
about 300 lines of hand-written codecs.
