# Reservations consumer: friction report

Two bounded contexts built only against Folio's public API, each with its
own definition, schema, database, pool and store:

- **inventory**, rooted on the SKU: `skus` records and `holds` as children.
  `stock` sets and restocks stock; `hold` (keyed by SKU and hold id) places,
  confirms, cancels and expires one hold, arming its own `expiry` deadline
  at the same address. It publishes `HoldLapsed` through the `hold_events`
  outlet when a hold with a reference expires.
- **orders**, rooted on the order id: `orders` records and `lines` as
  children. `order` places an order (one hold request per line through the
  `hold_commands` outlet), takes replies, confirms all lines once every line
  is held, and on any refusal or lapse fails the order and releases every
  held or confirmed line, including grants that arrive late.

The receivers that join them are `src/reservations/bridge.gleam`. Run
`./run.sh` with the toolchain on PATH: build, format check,
`reservations_memory`, `reservations_probes`, then `reservations_postgres`
against a disposable socket-only cluster with two databases.

## What held (evidence)

Five consecutive `./run.sh` runs exited 0. Per run: 43 to 56 serialization
failures in the server log, 0 deadlocks, 0 duplicate-key errors.

- **No oversubscription under concurrency.** 96 processes place holds of 1
  to 3 units (distinct hold ids, so distinct workflow instances) on one SKU
  of stock 40: placed quantity is exactly 40 in every run, 75 to 78 refused
  `Oversubscribed(requested, available)` with `requested > available`, the
  durable held total equals the placed total, and no caller ever saw `Busy`.
  A second wave of 54 to 56 concurrent confirmations, cancellations, new
  holds and stock changes ends with stock 50 ≥ confirmed + held (e.g. 20 +
  20); stock cuts were refused `BelowConfirmed`/`BelowCommitted` 6 of 8
  times. Only the serializable predicate read of the SKU's holds group
  protects the rule.
- **Confirm racing expiry has exactly one winner.** 30 confirmations,
  released at the edge of the expiry, race the deadline the supervised
  runtime delivers: 23 to 28 confirmed and 2 to 7 expired per run, never
  both, never neither; the confirmation's outcome always matches the stored
  status. (Since P6 the database stamps each confirmation, so one that
  lands after the expiry time is refused `Lapsed` before the deadline
  expires the hold, and fewer win: 5 of 30 in the run after the change.) Because confirm, cancel and expire
  share the hold's address, they serialize on one instance and confirm can
  disarm the deadline (`src/reservations/inventory.gleam:192`).
- **Handoff.** An order for two SKUs is confirmed in inventory; an order
  whose second SKU is refused releases the first hold; lost acknowledgements
  after the receiver committed (two on the inventory side, two on the orders
  side, one on the event channel) are redelivered under the same ID, each
  returns the outcome first recorded (checked by string comparison of
  outcomes), and nothing is held twice (a second hold would have been
  refused `HoldExists` and failed the order). A hold that lapses between
  the two confirmations fails the order, releases the confirmed line, and
  the late confirmation is answered `Stale`; a hold request delivered after
  its expiry is refused `AlreadyExpired`; a grant that arrives after its
  order failed is released at once.
- **Durability.** Fresh definitions reopen both schemas; every order, line
  and hold reads back as expected, no SKU is oversubscribed, nothing is due
  or quarantined, and `replay` reproduces a recorded order and hold.
- **Memory.** A fixed inventory schedule (oversubscription, lost reply,
  confirm versus expiry both ways, duplicate deadline delivery, a public
  `Expire` after confirmation) replays to an identical trace; 300 explored
  schedules replay identically and keep confirmed + held within stock.

## Findings, by severity

### R1. Blocked: the cross-context protocol cannot be run in memory or simulated

Tried: a deterministic, replayable schedule of both contexts exchanging
messages, with lost acknowledgements and reordering.

- `runtime.connect` takes only `Store(runtime.Postgres)`. In memory, an
  outlet's ticket is ready but delivering it fails `Unbound` forever
  (`src/reservations_memory.gleam:173`, trace asserted at `:187` and `:189`;
  `src/reservations_memory.gleam:238` for `hold_commands`). In
  `simulation.explore` such a ticket never drains, so a run that touches an
  outlet only ends when the budget does.
- `simulation` schedules one `Store(Memory)`; there is no way to put two
  contexts, or a link between them, in one schedule.
- A `Ticket` exposes only `due`, `workflow` and `id`. The published
  payload cannot be read, so the memory test cannot even forward
  what was published: it re-derives every message by hand from knowledge of
  `react` (`src/reservations_memory.gleam:240-262` and onward, the `carry`
  calls), which duplicates the orders logic it should be testing.

Consequence: compensation, lost acknowledgements and late messages are
proven only on PostgreSQL with wall-clock waits, not on replayable
schedules.

Proposal: a memory link and a multi-store schedule.

```gleam
runtime.connect_memory(store, outlet, fn(id, c, now) -> Nil)  // or:
sim.network([sim.node("inventory", inv_store), sim.node("orders", ord_store)])
|> sim.link(ord.commands, to: "inventory", deliver: fn(id, c, now, s) -> Result(s, Fault))
// actions: Transmit(index), LoseAck(index), Reorder(i, j)
runtime.payload(ticket, outlet) -> Result(c, Fault)   // test-only read of a published message
```

### R2. Unsafe: no reply path; a refusal cannot emit effects

Tried: inventory answers each hold request back to orders through its own
outlet. Impossible for refusals: `Refuse(reason)` carries no change and no
effects, so `react` never runs. The only alternatives are (a) turning every
refusal into an `Accept` that records a rejection (losing the typed refusal
for direct callers) or (b) carrying the answer back on the acknowledgement
path. I chose (b): the orders outlet's receiver submits the command to
inventory, translates the recorded typed outcome, and submits a reply to
orders under a derived ID (`src/reservations/bridge.gleam:30`, `:51`,
`:73`; with fault injection `src/reservations_postgres.gleam:126-168`).

Why it is unsafe or awkward:

- The two submits are not atomic. Between them, inventory has committed and
  orders does not know; correctness rests on the receiver returning an
  error so the runtime redelivers, and on inventory returning its recorded
  outcome (proven: `lose_once(..., "inventory:" <> id)`,
  `src/reservations_postgres.gleam:150`).
- The reply ID is a string convention (`id <> ":reply"`). Folio's
  idempotency is context-wide, so a receiver that fans one message out into
  several submits must invent distinct IDs by hand; reusing one gives
  `ReusedId`.
- Correlation is in the payload: the hold id is the order id so that the
  reply can find its order (`orders.Reply(command.hold, ...)`). Outlets
  carry no reply-to address.
- The receiving side must accept every redelivery even when its own outcome
  is a refusal (`Stale`), or the sender quarantines the message. Nothing in
  `connect`'s signature distinguishes "receiver refused" from "receiver
  failed".
- Replies (acknowledgement path) and events (`hold_events` outlet) are two
  channels with no relative order, so orders must handle `Expired` before
  `Granted`, `Granted` after `Failed`, and a late confirmation after a
  lapse (`src/reservations/orders.gleam:334`, `:343`). That is inherent to
  at-least-once messaging and the decision function expresses it well
  (*fine*), but every pairing had to be found by hand.

Proposal: a request outlet whose answer is delivered back in the same
transaction that consumes the outlet item.

```gleam
workflow.request(ctx, name, command: Codec(c), answer: Codec(a), reason: Codec(r),
                 reply: Address(Reply(c, a, r), _, _)) -> Request(c, a, r)
runtime.serve(store, request, fn(id, c, now) -> Result(Outcome(a, r), Fault))
// The runtime submits Reply(command, outcome) to `reply` under a derived,
// documented ID, atomically with consuming the request.
```

Alternatively allow effects on refusal (`Refuse(reason, effects)`), so a
receiver can publish "refused" through its own outlet.

### R3. Unsafe: turn time is caller-supplied and can run backwards on one instance (*probe*)

**Status: fixed** (PROPOSALS.md P6). The store owns turn time: PostgreSQL
stamps each turn with the database clock and `runtime.submit` takes no
time, and a memory store's clock is set with `runtime.at`, which refuses an
earlier time with `Invalid("time")`. The probe now shows that `at` refuses
99 after 150, so the later confirmation is decided at 150 and stays
`Lapsed`; a PostgreSQL store cannot be given a time at all. The finding as
filed:

`runtime.submit` takes `now` from the caller and Folio accepts a turn whose
`now` is earlier than a previous turn on the same instance.
`src/reservations_probes.gleam`: a confirmation at `now=150` is refused
`Lapsed`, then a confirmation of the same hold at `now=99` is accepted.

Consequence for the domain: the natural rule "a hold stops counting once
`now >= expires_at`" oversubscribes. With it, a placement at 150 takes the
expired hold's unit, then the confirmation at 99 confirms the old hold:
confirmed + held > stock (the probe computes this time-based usage and
shows it would admit the second hold). I made the rule depend only on
stored status (`src/reservations/inventory.gleam:37-52`), so capacity
returns only when the expiry turn runs; the cost is that capacity stays
blocked between `expires_at` and the deadline's delivery.

Related: the `now` handed to an outlet receiver is the sender's database
clock, and the receiver passes it to its own context, so with two database
servers inventory decides `AlreadyExpired` with the orders server's clock.
Using the receiver's own clock costs an extra `runtime.now` round trip per
message. (Fixed too: the receiver's turn is stamped by its own database;
the `now` the receiver gets is only information.)

Proposal: the store stamps turn time (database time on PostgreSQL, the
simulation clock in memory), or at least enforces per-instance monotonic
time: `submit` with `now` earlier than the instance's last turn is clamped
or refused `Invalid("time")`.

### R4. Repetitive/costly: a receiver that is not ready is retried at poll rate

**Status: fixed.** A receiver now answers with its own closed type,
`Result(Nil, error.Declined)`, never a `Fault`: `RetryLater(reason)` is
postponed by a growing delay (a quarter of its lateness, 100 ms to 10 s)
and never quarantined; `Rejected(reason)` is counted and quarantined on the
third. The receivers here map inventory's and orders' faults to one of the
two themselves, and the run prints `retry:hold_commands:not ready` where it
printed `delayed:hold_commands:Busy`. The receiver cannot choose the delay.

A receiver signals "retry later" by returning `Error(error.Busy)` (or
`Uncertain`), learned from `runtime.attempt`'s source, not from `connect`'s
documentation. The poller retries such items every poll with no backoff and
no failure count. Three receivers gated for at most 1.5 s produced 204 to
229 deferred deliveries per run (`delayed:hold_commands:Busy`, printed by
`src/reservations_postgres.gleam`), about 200 per second with two workers
at `poll_ms = 10`. A downstream service that is down for minutes is
hammered at that rate; one that fails permanently with `Busy` is never
quarantined.

Proposal: document the sink's fault contract in `connect`, and give the
receiver a retry signal with a delay that the runtime honours with backoff
and counts:

```gleam
pub type Delivery { Acknowledged  RetryAfter(ms: Int)  Reject(reason: String) }
runtime.connect(store, outlet, fn(id, c, now) -> Delivery)
```

### R5. Unsafe/repetitive: writing a dynamic set of child rows

**Status: fixed** (PROPOSALS.md P8). `data.cells(table)` reads the group
with write authority over every key in it, present or absent;
`data.upsert(cells, rows)` writes only the rows that changed and
`data.delete(cells, key)` removes one. The orders workflow now loads the
order cell and `data.cells` of its lines, and saves with `data.upsert`:
the `cells` traversal and the `panic` are gone. No `data.traverse` was
added; nothing here needs one any more.

An order writes the order row and any subset of its lines; the line keys
are known only after reading the group (replies) or from the command
(placement). `data.all` returns values, not cells, and `data` has no
traversal, so I wrote one (`cells`, `src/reservations/orders.gleam:148`),
read the group, then one `data.get` per key. `save` has to find each
changed line's cell again by key and `panic` when one is missing
(`src/reservations/orders.gleam:210`): a decision that changes a line the
loader did not fetch compiles and faults at run time.

Proposal:

```gleam
data.cells(table) -> data.Read(List(#(k, data.Cell(v))))   // a group read with write authority
data.traverse(list, fn(x) -> data.Read(y)) -> data.Read(List(y))
data.upsert(table, key, value) -> data.Write                // within an observed group
```

### R6. Repetitive: no list codec and no codec for variants with payloads (extends ledger 5)

**Status: fixed** (PROPOSALS.md P8). `codec.list`, `codec.option` and
`codec.variants` replace `wire.gleam` (deleted, 47 lines) and every
two-way hand-written codec: `contract.gleam` went from 287 to 238 lines
and `orders.gleam` from 475 to 439 (codecs and the traversal of R5), and
the consumer no longer depends on `gleam_json`. Each case is declared
once and the decoders are derived. Remains: a payload-free case is still
named three times (declaration, list, encoder branch), so the codecs are
safer more than they are shorter; both contexts still share one contract
module, because an outlet carries the sender's codec.

An order carries a list of lines; `folio/codec` has no list. I wrote
`wire.list` and a JSON-array `wire.fields` helper
(`src/reservations/wire.gleam:14`, `:31`) and still wrote every variant
twice: about 200 of `contract.gleam`'s 287 lines and 95 of `orders.gleam`'s
are codecs for 4 commands, 2 answers, 3 refusal types and 1 event. The
receiving context must decode the sender's codec exactly (outlets carry the
sender's `Codec(c)`), so both contexts depend on one shared contract module.
`codec.enum` and `columns.enum` removed the status boilerplate (*fine*).

Proposal: `codec.list(c)`, `codec.option(c)` and a variant builder as in
ledger finding 5.

### R7. Partly: "no oversubscription" is written once but applied by every writer (extends ledger 1 and 4)

The rule is one pure function, `inventory.admit`
(`src/reservations/inventory.gleam:56`), over one shared read, `capacity`
(`:88`). Both writers that can break it must call it in their loaders
(`stock` at `:151`, `hold`'s placement at `:168`). `hold` also serves
confirm, cancel and expire, which must not read the group (every extra
group read adds serialization conflicts with concurrent placements), so the
facts type is `Unread | Known(..)` and the decision has a branch that
panics (`:279`), exactly ledger finding 4.

What this domain adds to proposal P1 (context invariants):

- The invariant's natural form is time-dependent; `holds: fn(a) -> Bool`
  would need the turn's `now`, which was unsafe while R3 stood; with
  stamped time (P6) it is monotonic per instance.
- A breach reported as `Violated(name)` is not enough for a caller: orders
  and direct callers want `Oversubscribed(requested, available)`. So the
  placement would still read capacity to answer well, and the invariant
  would be a backstop rather than a replacement for the read. P1 is still
  worth having for that: a future writer (say, "extend a hold's quantity")
  that forgets the read would be caught.

### R8. Fine

- **Expiry race.** Putting place, confirm, cancel and expire on one
  address keyed by `#(sku, hold)` made the race a non-issue: one instance,
  one serializable turn, disarm works. Ledger finding 3 forced this shape,
  and here it is the right shape.
- **Separate deployments.** Two databases, two pools, two
  `migrate`/`open`, two connected stores and four `runtime.supervised`
  workers under one `static_supervisor` worked without friction.
  `runtime.start` refusing a store with an unconnected outlet caught a
  wiring mistake early.
- **Deduplication.** Submitting under the outlet's ID is enough for the
  receiver to deduplicate, including after its own state changed (a
  redelivered grant returned `Accepted(Pending)` after the order had
  failed, `src/reservations_memory.gleam`, the second `"m1"` carry).
- **Compensation** is ordinary decision logic (`fail`,
  `src/reservations/orders.gleam:363`); no saga construct was missing. The
  messages to send must travel inside the change type because `react`
  sees only the change (ledger finding 7).
- Known findings seen again, nothing new: `Expire` is a public address and
  must re-check time (ledger 9, `inventory.gleam:296`); deadline delivery
  outcomes are invisible (ledger 8), so the race is judged by reading the
  hold back.
- **Observing the outcome of a delivered deadline: fixed** (P3).
  `runtime.deliver` returns what the delivery recorded and the simulator's
  `Delivered` frame carries it, so `reservations_memory` asserts the expiry
  deadline's own `Accepted(Now(Expired))` in the hand-carried handoff and
  in the fixed schedule (where the redelivery shows one outcome), decoded
  with the hold address's codecs (`held`). Since the 1.0 cut the
  simulator's `Answer` and `Tentative` carry the recorded outcome too, not
  inspected text, so the fixed schedule's answers are decoded the same way. The PostgreSQL race
  still reads each hold back: it checks the final state, which needs that
  read anyway, and the worker's `Processed` event names the work item, not
  the hold.

## Imports

At the time of the report the consumer needed the `folio` module (decision
constructors, outcomes, `Problem`, `Memory`/`Postgres`, `Outlet(c)`,
ticket accessors, `replay`) and `folio/mapping` for every workflow, and
registered outlets with `context.outlet`. On the 1.0 surface it imports
only `context`, `workflow`, `storage`, `data` and `runtime`, with `codec`,
`columns`, `error` and `simulation`; declaring an outlet registers it.
`gleam/otp/static_supervisor` still runs both contexts' workers.

## Invariants and how they are enforced

| Invariant | Enforced by |
| --- | --- |
| confirmed + held ≤ stock | `admit` in two loaders over one predicate read (R7); serializable isolation under concurrency |
| exactly one of confirm / expire wins | one instance per hold, serializable turn, disarm |
| a delivered message changes a receiver at most once | the outlet's stable ID submitted as the receiver's message ID |
| an order is all confirmed or all released | the orders decision (`fail`, late-grant release); proven on PostgreSQL only (R1) |
| a hold request after expiry is refused | inventory compares `expires_at` with the turn's stamped `now` (R3, fixed) |
