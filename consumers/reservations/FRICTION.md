# Reservations consumer: friction report

Two bounded contexts built only against Folio's public API, each with its
own definition, schema, tables, migrations, queries, pool and store. Each
runs in a database of its own, and they talk only through messages.

- **inventory**, rooted on the SKU: the tables `skus` and `holds`. `stock`
  sets and restocks the level; `hold` (keyed by SKU and hold id) places,
  confirms, cancels and expires one hold, arming its own `expiry` deadline
  at the same address. It publishes `HoldLapsed` through the `hold_events`
  outlet when a hold with a reference expires.
- **orders**, rooted on the order id: the tables `orders` and `lines`.
  `order` places an order (one hold request per line through the
  `hold_commands` outlet), takes replies, confirms all lines once every line
  is held, and on any refusal or lapse fails the order and releases every
  held or confirmed line, including grants that arrive late.

The receivers that join them are in `src/reservations/bridge.gleam`. Run
`./run.sh` with the toolchain on PATH: build, format check,
`reservations_memory`, `reservations_probes`, then the migrations and
`squirrel check`, `reservations_postgres` and the audit query against a
disposable cluster.

## What held (evidence)

Five consecutive `./run.sh` runs exited 0. Per run: 45 to 51 serialization
failures in the server log, 0 deadlocks, 0 duplicate-key errors.

- **No oversubscription under concurrency.** The SKU's row counts what its
  holds take, and a placement reads that row and moves it. 96 processes
  place holds of 1 to 3 units, each on an instance of its own, on one SKU of
  stock 40: the placed quantity was exactly 40 in every run, 75 to 77 were
  refused `Oversubscribed(requested, available)`, the stored holds add up to
  the placed quantity, and no caller saw `Busy`. A second wave of 55 or 56
  concurrent confirmations, cancellations, new holds and stock changes ends
  with stock 50 ≥ confirmed + held, while 40 runs of the audit query find
  the counter equal to the sum of the holds. The same test fails when the
  protection is taken away: with Folio's turns at `READ COMMITTED` it stops
  at `Constraint("skus_not_oversold")`, and without that `CHECK` as well it
  counts 52 units placed out of 40.
- **Confirm racing expiry has exactly one winner.** 30 confirmations at the
  edge of the expiry race the deadline the supervised runtime delivers: 2 to
  8 confirmed and 22 to 28 expired per run, never both, never neither, and
  each confirmation's outcome matches the stored status. Confirm, cancel and
  expire share the hold's address, so they serialize on one instance and
  confirm can disarm the deadline.
- **Handoff.** An order for two SKUs is confirmed in inventory; an order
  whose second SKU is refused releases the first hold; five lost
  acknowledgements after the receiver committed are redelivered under the
  same ID, each returns the outcome first recorded, and nothing is held
  twice. A hold that lapses between the two confirmations fails the order,
  releases the confirmed line, and the late confirmation is answered
  `Stale`; a hold request delivered after its expiry is refused; a grant
  that arrives after its order failed is released at once.
- **Durability.** Fresh definitions reopen both schemas; every order, line
  and hold reads back as expected, nothing is due or quarantined, and
  `replay` reproduces a recorded order and hold.
- **Memory.** A fixed inventory schedule replays to an identical trace; 300
  explored schedules replay identically and keep confirmed + held within
  stock.
- **Two ports, one behaviour.** `src/reservations/scenario.gleam` sends one
  list of commands to each context in memory and on PostgreSQL, and expects
  the same answers and the same state.
- **The audit finds a breach.** After the run, a write past the counter
  makes `audit.sql` name the SKU, its counter and its sum.

## Findings on written ports

### W1. Unsafe: a number too large for its column passes in memory and faults on PostgreSQL

`orders` accepts any positive quantity. A line of 2^70 units was
`Accepted(Pending)` in memory and `Error(Port("an integer does not fit
bigint"))` on PostgreSQL. `port.bigint` rightly stops the wrapped value, but
it runs in `save`, which cannot refuse, so a customer's bad number becomes a
fault: the caller gets no durable answer, and a message carrying it would be
counted and quarantined. The memory port has no column, so neither
`checked` nor a simulation shows it.

Proposal: say beside `port.bigint` that `decide` must bound every number a
command brings, and offer the bound as a plain predicate it can call.

### W2. Unsafe: `checked` does not see the counter

`hold`'s state is the hold. The counter on the SKU's row is a fact to it, so
a `save` that forgets to move it still loads the evolved state, and
`runtime.checked` is satisfied. Removing that statement was found by the
shared scenario, at the first placement that should have been refused. The
documentation of `checked` says it does not cover a table `load` does not
read; here `load` does read the row, but as a fact. The rule for an author:
whatever `save` writes beside the state needs a test and an audit of its own.

### W3. Fine, with one caveat: `checked` found a wrong `evolve`

`evolve` of `order` replaced lines but never added any, so the evolved state
of a new order had none. Nothing compared the two while `save` wrote from the
change alone. On PostgreSQL `checked` answers `Port("the state loaded after
the save is not the evolved state")` for it at once. In memory it does not:
that port saves `after`, so what it loads is what `evolve` made, right or
wrong. Only the next command shows it.

### W4. Repetitive: state is described once more for replay

`port.recorded` needs a codec for the state and one for the facts, which
nothing else uses: 69 lines in the two contexts, beside the SQL, the row
decoding and the memory value that already describe the same data. Leaving
it out costs `replay`, not audit or deduplication, so `stock` has none.

### W5. Repetitive: two ports, and a type annotation in each callback

The memory ports and the value they hold are the price of the simulation:
42 lines for `inventory` and 12 for `orders`. Inside `port.memory(load:
fn(skus, c) { … })` the compiler does not know the type of `skus`, even when
the enclosing function declares its result, so every callback that reads a
field spells out its parameter.

### W6. Awkward: a query shared by a turn and a screen can only fail with an opaque value

`load` and the application's own read of an order want the same function
(`read` in `orders.gleam`). `port.rows` and the others do work outside a
turn, on `pog.named_connection(pool)`, but their error is `port.Failure`,
which a caller cannot take apart or turn into a `Fault`. A service that wants
to answer "try later" or "not found" from such a read has to write the
decoding twice. Nothing in the documentation says whether the helpers may be
used outside a turn.

Proposal: state that they may, and give `Failure` a function to `Fault`.

### W7. Awkward: two contexts of one project in two databases

`folio/migration` writes every context's files into `priv/migrations`, and
Cigogne applies a whole folder. A project whose contexts live in different
databases gets every schema in each. `--migration-folder` exists, but then
the files must be moved by hand, and Squirrel needs one database with all of
them. `run.sh` copies the migrated database twice and drops the other
context's schema in each copy.

### W8. Fine

- **Tables of one's own.** The rules did not change. The queries are 12 short
  files, one statement each; the generated functions kept column names and
  types honest, and `squirrel check` in `run.sh` finds a stale one.
- **Facts beside state.** `Shelf` as a fact of `hold` and `Usage` as a fact
  of `stock` say what each decision reads and does not change.
- **The mode names the memory value.** `Definition(Memory(Dict(String,
  Sku)))` and the one for orders are different types, which showed that
  `bridge` had asked for two contexts of one mode.
- **A list in the state** (`lines`) needs `ORDER BY … COLLATE "C"` in its
  query and a sort in `evolve`. The rule is written down where a port's
  author looks.

## Findings on the whole library

The numbers are those that `PROPOSALS.md` refers to.

### R1. Blocked: the cross-context protocol cannot be run in memory or simulated

Tried: a deterministic, replayable schedule of both contexts exchanging
messages, with lost acknowledgements and reordering.

- `runtime.connect` takes only a PostgreSQL store. In memory, an outlet's
  ticket is ready but delivering it fails `Unbound` forever (`stuck_outlet`
  in `reservations_memory.gleam`). In `simulation.explore` such a ticket
  never drains, so a run that touches an outlet only ends when the budget
  does.
- `simulation` schedules one memory store; there is no way to put two
  contexts, or a link between them, in one schedule.
- A `Ticket` exposes only `due`, `workflow` and `id`. The published payload
  cannot be read, so the memory test re-derives every message by hand from
  knowledge of `react` (the `carry` calls), which duplicates the orders
  logic it should be testing.

Consequence: compensation, lost acknowledgements and late messages are
proven only on PostgreSQL with wall-clock waits, not on replayable
schedules.

Proposal: a memory link and a multi-store schedule.

```gleam
sim.network([sim.node("inventory", inv_store), sim.node("orders", ord_store)])
|> sim.link(ord.commands, to: "inventory", deliver: fn(id, c, now, s) -> Result(s, Fault))
// actions: Transmit(index), LoseAck(index), Reorder(i, j)
runtime.payload(ticket, outlet) -> Result(c, Fault)   // test-only read of a published message
```

### R2. Unsafe: no reply path; a refusal cannot emit effects

`Refuse(reason)` carries no change and no effects, so `react` never runs and
inventory cannot publish "your hold was refused". The alternatives are to
turn every refusal into an `Accept` that records a rejection, which loses
the typed refusal for direct callers, or to carry the answer back on the
acknowledgement path. `bridge` does the second: the orders outlet's receiver
submits the command to inventory, translates the recorded outcome, and
submits a reply to orders under a derived ID.

- The two submits are not atomic. Between them, inventory has committed and
  orders does not know; correctness rests on the receiver returning an
  error so the runtime redelivers, and on inventory returning its recorded
  outcome.
- The reply ID is a string convention (`id <> ":reply"`). Idempotency is
  context-wide, so a receiver that fans one message out into several submits
  must invent distinct IDs by hand; reusing one gives `ReusedId`.
- Correlation is in the payload: the hold id is the order id so that the
  reply can find its order. Outlets carry no reply-to address.
- The receiving side must accept every redelivery even when its own outcome
  is a refusal (`Stale`), or the sender quarantines the message. Nothing in
  `connect`'s signature separates "receiver refused" from "receiver failed".
- Replies and events are two channels with no relative order, so orders
  handles `Expired` before `Granted`, `Granted` after `Failed`, and a late
  confirmation after a lapse. That is inherent to at-least-once messaging and
  the decision function expresses it well, but every pairing had to be found
  by hand.

Proposal: a request outlet whose answer is delivered back in the same
transaction that consumes the outlet item, or effects on a refusal.

```gleam
workflow.request(ctx, name, command: Codec(c), answer: Codec(a), reason: Codec(r),
                 reply: Address(Reply(c, a, r), _, _)) -> Request(c, a, r)
runtime.serve(store, request, fn(id, c, now) -> Result(Outcome(a, r), Fault))
```

### R3. Fixed: turn time was caller-supplied and could run backwards (*probe*)

The store owns turn time: PostgreSQL stamps each turn with the database
clock, and a memory store's clock only moves forward (`reservations_probes`
shows `at` refusing 99 after 150). The rule still depends only on stored
status, so capacity stays taken between `expires_at` and the delivery of the
deadline. The `now` an outlet's receiver gets is the sender's clock and is
only information; the receiver's turn is stamped by its own database.

### R4. Fixed: a receiver that is not ready is postponed

A receiver answers `RetryLater(reason)`, postponed by a growing delay and
never quarantined, or `Rejected(reason)`, counted and quarantined on the
third. Three receivers gated for up to 1.5 s gave 21 to 24 deferred
deliveries a run. The receiver cannot choose the delay.

### R5. Closed: writing a dynamic set of child rows

`save` upserts the lines that changed, one statement each, sorted by SKU so
that every turn writes them in one order. No cells, traversal or lookup by
key is left.

### R6. Mostly fixed: codecs for variants with payloads

`codec.list`, `codec.option` and `codec.variants` cover the messages. A
payload-free case is still named three times (declaration, list, encoder
branch). Both contexts share one contract module, because an outlet carries
the sender's codec. Every command, answer and refusal codec is wrapped with
`codec.initial`, as the documentation asks of a first release; nothing
reminds an author who leaves it out.

### R7. Open: the stock rule is written once but applied by every writer

`inventory.admit` is the one rule, and both workflows that can break it must
call it with a total they loaded. Folio no longer has a place to declare such
a rule, so what stands behind a writer that forgets is the application's own:
the `CHECK` on the SKU's row, which ends the turn with
`Constraint("skus_not_oversold")`, and the audit query for a writer that
forgets the counter itself.

- A `Constraint` fault is a backstop, not an answer: orders and direct
  callers want `Oversubscribed(requested, available)`.
- `hold` also serves confirm, cancel and expire, which must not read the
  SKU's row, because each extra read conflicts with concurrent placements. So
  its facts are `Unread | Unknown | Shelf(..)`, and `decide` has a branch
  that panics for a placement without its shelf. The types cannot tie the
  facts to the command.
- `stock` needs the confirmed quantity for its refusal, which the counter
  does not hold, so a stock change also sums the confirmed holds. It is the
  quiet path.

### R8. Fine

- **Expiry race.** Place, confirm, cancel and expire on one address keyed by
  `#(sku, hold)` made the race a non-issue: one instance, one serializable
  turn, disarm works.
- **Separate deployments.** Two databases, two pools, two `open`, two
  connected stores and four `runtime.supervised` workers under one
  `static_supervisor`. `runtime.start` refuses a store with an unconnected
  outlet.
- **Deduplication.** Submitting under the outlet's ID is enough for the
  receiver to deduplicate, including after its own state changed.
- **Compensation** is ordinary decision logic (`fail` in `orders.gleam`). The
  messages to send, and the hold's name, travel inside the change
  (`HoldChange`, `Change`), because `react` sees no command.
- **Delivered deadlines.** `Expire` is a public address and must check the
  time again. `runtime.deliver` and the simulator return what a delivery
  recorded, so the memory runs assert it, decoded with the hold's codecs; a
  worker's `Processed` event names the work item, not the hold, so the
  PostgreSQL race reads the holds back.

## Invariants and how they are enforced

| Invariant | Enforced by |
| --- | --- |
| confirmed + held ≤ stock | `admit` in both workflows, over a counter read in the serializable turn; a `CHECK` on the row |
| the counter is the sum of the holds | `save` of `hold`, the only writer of either; the audit query |
| a hold is on a known SKU, a line in a known order | the refusals `UnknownSku` and `UnknownOrder`; foreign keys |
| exactly one of confirm / expire wins | one instance per hold, serializable turn, disarm |
| a delivered message changes a receiver at most once | the outlet's stable ID submitted as the receiver's message ID |
| an order is all confirmed or all released | the orders decision; proven on PostgreSQL only (R1) |
| a hold request after expiry is refused | inventory compares `expires_at` with the turn's stamped `now` |
