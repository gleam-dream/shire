# Ledger consumer: friction report

A receivables ledger built only against Folio's public API: one context
rooted on the account id, three named tables (`accounts`; `invoices` and
`payments` as child groups of `accounts`) and four workflows (`credit`,
`invoice`, `payment`, `collection`) writing overlapping rows. The credit
limit rule (`policy.admit`) is written once and applied by `credit` and
`invoice` over one shared read (`ledger.standing`, `src/ledger.gleam:83`).

Run `./run.sh` (toolchain on PATH). It runs `src/ledger_memory.gleam`,
`src/ledger_probes.gleam` (one runnable reproduction per finding marked
*probe*) and `src/ledger_postgres.gleam` against a disposable cluster.

## What held

- **The cross-row invariant holds under concurrency.** 48 processes issue
  100 against one account with limit 1000; exactly 10 commit, 38 get a typed
  `OverLimit(_, 1000)`, none faulted, open total 1000. A mixed race of
  issues, payments, cancellations and limit changes conserves the open total
  and keeps it within the final limit. The server log shows 27 serialization
  failures per run, so PostgreSQL, not luck, arbitrated. Issue is
  `workflow.under(account, invoice)`, so concurrent issues are different
  instances and only the serializable predicate read protects the limit.
- **Duplicates.** Same ID and payload returns the original outcome even after
  the facts changed (a retry that would now be over the limit returns the
  recorded acceptance); a different payload or destination gives `ReusedId`;
  12 racing identical submissions share one outcome; 8 racing payloads under
  one ID give 1 acceptance and 7 `ReusedId`; one payment ID raced on two
  invoices commits one row and one `DuplicatePayment`, with no duplicate-key
  fault.
- **Memory and PostgreSQL agree.** The same scenario runs on both; audits
  match apart from the turn time; `replay` reproduces recorded decisions
  after reopening; 300 explored schedules replay to identical traces and
  keep the invariant.
- **Stamped time.** PostgreSQL stamps each turn with the database clock
  (P6), and invoice due dates are absolute, so the scenario takes a base:
  PostgreSQL picks one a second ahead of the database clock, runs its
  business turns before any deadline, then waits until all have passed and
  delivers them in due order; memory runs the same commands from the same
  base and steps its clock through each deadline (settled, reminded,
  nothing, overdue after grace).
- **Typed state works for relational rows.** `columns.map` gives `Account`,
  `Invoice` (with `Status` and `Stage` ADTs) and `Payment` records; rules see
  only application types.

## Findings, by severity

Status after review in production (2026-12-21):

| Finding | Status |
| --- | --- |
| 2 | Fixed: `storage.children` declares and registers a child group; the ledger no longer reaches `context.scope`, and the 1.0 surface has no public `@internal` function. |
| 5 | Fixed: `codec.variants` declares each case once (`codec.variant`, `codec.constant`); the encoder is one exhaustive `case` and the decoder is derived, so a missing or wrong decode branch can no longer compile. `src/ledger/wire.gleam` went from 298 to 257 lines and lost `via` and the hand-written step and stage name functions; formats are now structural (`variants.[...]`) instead of named (`ledger.credit.v1`). Remains: a case left out of the list is refused at write time (`Invalid`), not at build, and there is no build-time self-test on sample values; the single shared `Refusal` type is still the consumer's choice. |
| 11 | Fixed: a group passed as a `children` parent no longer compiles, because `data.within` returns a `Slice` table and `children` takes a whole records table (rejection 'a slice as a children parent' in `scripts/rejections`); the probe is gone. Grandchild tables remain unsupported. |
| 1 | Fixed: `context.invariant` declares `credit_limit` once, guarded by `storage.by_key(accounts)` and `storage.by_group(invoices)`. A deliberately forgetful `reopen` workflow is refused with `InvariantViolation("credit_limit")` serially and under concurrency; without the invariant it breaks the limit. |
| 8 | Fixed: `runtime.deliver` returns `runtime.Recorded(workflow, outcome)` and `runtime.audit_delivery(store, id)` finds the turn. |
| 10 | Fixed: declaring an address registers it, so `context.build` refuses an address with no workflow (`Undefined("target")`); the probe asserts that now. |
| 3, 4, 6, 7, 9, 12 | Open; design work tracked in the production work log. |

### 1. Unsafe: the cross-row invariant lives in each writer's loader, not in the context

Tried: state "open total ≤ limit" once. Wrote the rule once
(`src/ledger/policy.gleam:62`) and the read once (`src/ledger.gleam:83`),
but each workflow that can raise the open total must remember to call
`standing` in its loader (`src/ledger.gleam:187` for issue, `:167` for credit). A new
workflow (say, reopening a cancelled invoice) that forgets the group read
compiles, passes every serial test, and breaks the limit both serially and
under concurrency. Nothing ties a table's invariant to the turns that write
that table.

**Status: fixed** (P1). `src/ledger.gleam` declares the limit once with
`context.invariant`. The runtime reads `standing` for every account a turn
wrote, on that turn's post-write state inside its transaction, and a
failure is the durable outcome `InvariantViolation("credit_limit")`.
`credit` and `invoice` still read `standing` in their loaders, now only to
answer with a typed `OverLimit` or the headroom. The negative control,
`reopen`, reads only its own invoice: `ledger_memory` and `ledger_postgres`
show it breaking the limit without the invariant (`ledger.without_invariant`)
and refused with it, serially and racing eight issuers. Remaining risk: a
table left out of `guards` is unchecked, now in one declaration.

Proposal as filed: a context-level invariant the runtime evaluates, inside
the same transaction, after any turn whose writes touch the tables it reads:

```gleam
context.invariant(
  builder,
  name: "credit_limit",
  over: fn(account: k) -> data.Read(a),       // root key -> predicate read
  holds: fn(a) -> Result(Nil, r),             // typed refusal on breach
) -> Builder(Root(k))
```

### 2. Blocked: parent-child tables need `@internal` `context.scope`

Tried: `invoices` and `payments` as child groups of `accounts`. `storage`
offers `records`, `table`, `define`, `value`, `read`, nothing for groups or
children. The only route to the builder's space is
`folio.space(context.scope(ctx))` (`src/ledger.gleam:102`), and
`context.scope` is `@internal` (`src/folio/context.gleam:27`). It compiles
with `--warnings-as-errors` and no warning, so the four-module boundary is
not enforced at all. Declaring them then needs `data.children` and
`data.grouped` beside `storage.define` (`src/ledger.gleam:290`).

Proposal:

```gleam
storage.children(ctx, name, group: String, parent: Table(String, p),
                 key: String, fields: Fields(v)) -> data.Groups(String, String, v)
storage.grouped(groups) -> data.Definition   // or make storage.define generic
storage.group(groups) -> fn(g) -> data.Read(List(#(k, v)))   // a reader
```

### 3. Unsafe/blocked: deadline slots belong to one workflow instance (*probe*)

Tried: "collection is cancelled when paid". The due deadline is armed by
the `invoice` instance (`src/ledger.gleam:207`); `payment` and `collection`
are other instances. `workflow.disarm("due")` from another workflow at the
same root is accepted and silently does nothing
(`src/ledger_probes.gleam:70`). Consequences:

- Cancel had to share the `invoice` endpoint with Issue just to disarm, which
  forces finding 4.
- "Cancelled when paid" is only expressible as the target refusing a stale
  deadline (`Settled`, `src/ledger.gleam:407`); the pending row stays until
  it fires.

Proposal: address a slot explicitly, or fail loudly on a slot nobody armed:

```gleam
workflow.disarm_at(address: Address(c, a, r), command: c, slot: String) -> Effect
// owner = (address, key(command)); compile_effects validates the address
```

### 4. Unsafe: one load and one facts type per endpoint, whatever the variant

Tried: Issue needs the account and every invoice; Cancel needs one invoice.
`storage.rows` (then `mapping.rows`) has one `bundle`, one `facts` type
for the whole command type, so the facts became `Exposure = Unread | Known(..)`
(`src/ledger.gleam:58`) and `decide` carries a branch that cannot happen:
`Issue(..), None, Unread -> panic as "issue without exposure"`
(`src/ledger.gleam:355`). Reading the group for Cancel too would avoid the
panic but adds needless serialization conflicts with concurrent issues.

Proposal: per-variant routing inside one endpoint, each with its own
mapping and facts, sharing instance and slots:

```gleam
workflow.route(address, fn(c) -> Variant)  // or
workflow.define_each(address, [workflow.case_(matches, rows, decide), ...], evolve, react)
```

### 5. Repetitive/unsafe: hand-written codecs, unchecked decode side (*probe*)

`src/ledger/wire.gleam` is 305 lines; about 200 are codecs for 3 command
types, 3 answers, 1 refusal type and 2 text enums, each variant written once
to encode and once to decode (`refusal`, `src/ledger/wire.gleam:217`, is 40
lines for 12 variants). The compiler checks the encode `case` for
exhaustiveness but not the decode side. A variant whose decode branch is
missing or wrong compiles; the decision then fails as
`Error(Invalid("<format>"))`, a fault, not a refusal
(`src/ledger_probes.gleam:144`). To keep codecs manageable I used one
`Refusal` type for all four workflows, so each endpoint's refusal type
admits variants it can never return (payment cannot be `OverLimit`).

Proposal: builders that state each variant once:

```gleam
codec.enum(format, [#("open", Open), #("paid", Paid), ...]) -> Codec(a)
codec.tagged(format, fn(a) -> #(String, List(String)), ...)  // or a variant DSL
columns.enum(name, [#("open", Open), ...]) -> Fields(a)
```

and a build-time round-trip self-test of declared codecs on sample values.

### 6. Unsafe for a real ledger: the open total reads the whole history (*probe*)

The read language has point, range, count. No filter on a column and no
aggregate, so the open total reads every invoice of the account, including
paid and cancelled ones (`src/ledger.gleam:89`). DESIGN asks to bound
group sizes; with `data.at_most` the bound becomes a fault: once an account
has more rows than the bound, every issue for it returns
`Error(ReadLimit(..))` forever (`src/ledger_probes.gleam:173`). The
alternative, a denormalized `open_cents` column on `accounts`, moves the
invariant into every writer's save function (finding 1, worse).

Proposal: an indexed predicate or aggregate that both backends can journal:

```gleam
data.where(groups, column: String, equals: String) -> Groups(...)  // partial range
data.sum(table, column: String) -> data.Read(Int)                  // observed predicate
```

### 7. Repetitive: `react` does not see the command; `evolve` is redundant with rows

Every change type repeats ids already in the command, because `react(next,
change, now)` cannot see the command: `Issued(account, invoice, value)`,
`Escalation(account, invoice, value)` (`src/ledger.gleam:65`, `:78`). With
`storage.rows` (then `mapping.rows`), state is rebuilt from rows each
turn, so all four `evolve` functions are
`fn(_, change) { Some(change.value) }` and every `save` writes from the
change, not the evolved state (`src/ledger.gleam:199`, `:203`). `evolve` only exists to
feed `react`.

Proposal: `react(next, change, command, now)`, and a rows-specific
`workflow.define` whose `save` takes the change and drops `evolve` when the
state is derived from rows.

### 8. Surprising: a delivered deadline's outcome is invisible (*probe*)

`runtime.deliver` returns `Ok(store)` whether the target accepted or
refused. `folio.audit(store, work_id(ticket))` is `Ok(None)` because audit
prefixes `input:` (`src/folio.gleam:904`), and deliveries are journaled
under the work ID. `replay_delivery` gives only Reproduced/Diverged. The
simulator's `Delivered` frame has no outcome either. I verified collection
by reading the invoice's `stage` back (`src/ledger/scenario.gleam:127`).

Proposal: `runtime.deliver(...) -> Result(#(Store(m), Delivered), Fault)`
with `Delivered(target, outcome: String)`, and `audit_delivery(store,
ticket)`.

**Status: fixed** (P3). `runtime.deliver` returns the store with
`runtime.Recorded(workflow, outcome)`, where `outcome` is a
`runtime.Outcome(String, String)` holding the answer or refusal as encoded
text; a redelivery returns the outcome recorded first.
`runtime.audit_delivery(store, id)` finds the turn, with its outcome,
and the worker's `Processed` event and the simulator's `Delivered` frame
carry the outcome too. The scenario now asserts each deadline's own
outcome (`Refused(Settled)`, `Accepted(Reminded)`, `Accepted(Overdue)`,
`src/ledger/scenario.gleam`) instead of reading the invoice's stage back,
and the probe shows the refusal and the audit. Remaining friction: the
outcome is text, so the scenario decodes it with the collection address's
codecs in a helper (`collected`), now with `codec.decode`, which also
requires the canonical spelling.

### 9. Unsafe: deadline targets are public addresses

The `collection` address is a normal address; any caller can
`runtime.submit` a `Collect` before the due time. `decide_collection` has
to re-check `now >= due` (`src/ledger.gleam:410`, exercised by the
scenario's `early` submission). Proposal:
`workflow.internal(...)`, an address that `runtime.submit` rejects and only
`deliver` accepts.

### 10. Unsafe: an unregistered effect target builds fine (*probe*)

Arming a deadline at an address never added with `context.workflow`
passes `context.build`; every turn that arms it fails with
`Error(Mismatch("target"))` at run time (`src/ledger_probes.gleam:231`;
checked in `compile_effects`, `src/folio.gleam:311`). Since addresses are
values, the builder could record them when a workflow references them.
Proposal: `workflow.define(..., targets: [workflow.target(collection)])` or
an `Address` that can only be created by registering it.

**Status: partly fixed** (decision 2 of [SURFACE.md](../../SURFACE.md)).
The case this probe found is fixed: `workflow.at`, `under` and `apart`
return the builder with the address registered, and `context.build`
refuses a registered address with no workflow:
`Error(Undefined("target"))`, which the probe asserts. Still open: an
effect target the builder never saw, an address of another definition or
one declared on a builder that was then dropped and captured in a
`react` closure, is checked only in the turn, where it fails with
`Mismatch`.

### 11. Library bug: a grandchild table fails with the wrong error (*probe*)

`data.children(space, "payments", "invoice_id", data.within(invoices,
"acme"), ...)` compiles, because `within` returns a `Table(String, v)`.
`data.describe` rejects it with `Mismatch("payments")`
(`src/folio/data.gleam:187`), but `folio.build` replaces that with
`WrongSpace(<context name>)` (`src/folio.gleam:519`), which names neither
the table nor the cause (`src/ledger_probes.gleam:23`). Consequence for the
model: payments cannot reference invoices; `invoice_id` is a plain field
with no foreign key, so "a payment belongs to an existing invoice" is
enforced only by the payment rule. Proposal: keep the table name and
reason (`Problem: InvalidParent(table)`), and type `children`'s parent as a
records table that is not itself grouped.

**Status: fixed** (decision 3 of [SURFACE.md](../../SURFACE.md)). A table's
type carries its kind: `data.within` returns a `Slice`, and
`storage.children` takes a `Table(Whole(Record), String, p)` parent, so the
call above no longer compiles. `scripts/rejections` keeps it as 'a slice as
a children parent', and the probe was removed. Payments still cannot
reference invoices.

### 12. Minor

- *Repetitive.* Every outcome is wrapped with the store:
  `Ok(#(store, runtime.Accepted(..)))`. On PostgreSQL the store never changes,
  so a check that compares outcomes needs a helper
  (`outcome`, `src/ledger_postgres.gleam:88`).
- *Repetitive.* `storage.value(...)` cannot be bound once and reused by two
  workflows with different change types (Gleam let bindings are
  monomorphic); it is rebuilt per workflow.
- *Fine but opaque.* 48 concurrent issues gave zero `Busy`: the runtime's
  internal retries and admission throttle absorbed every conflict. A
  consumer cannot see attempts per turn; I needed the server log to prove
  contention happened. A per-turn attempt count in an event would help.

## Imports

At the time of the report the ledger needed the `folio` module (decision
constructors, outcomes, `Problem`, `space`, `audit`, `replay`), `folio/data`
for child declarations, `folio/mapping` for multi-row workflows, and the
`@internal` `context.scope`. On the 1.0 surface it imports only `context`,
`workflow`, `storage`, `data` and `runtime`, with `codec`, `columns`,
`error` and `simulation`.

## Invariants not enforced by the library

- Credit limit: enforced, but only because every raising workflow reads the
  group (finding 1).
- A payment references an existing invoice of its account: domain code only
  (finding 11; grandchild tables are unsupported).
- Collection stops when an invoice is settled: by refusal at fire time, not
  by cancelling the deadline (finding 3).
- Collection steps happen only after due time: domain check, because the
  deadline target is public (finding 9).
