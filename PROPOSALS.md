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
- Effect targets checked at build rather than faulting every turn.
- Per-variant loads within one endpoint.
- Attempt counts in runtime events.
