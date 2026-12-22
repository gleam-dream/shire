# Reservations consumer: friction report

Two bounded contexts built only against Folio's public API, each with its
own definition, schema, tables, migrations, queries, pool and store. Each
runs in a database of its own, and they talk only through messages.

- **inventory**, rooted on the SKU: the tables `skus` and `holds`. `stock`
  sets and restocks the level; `hold` (keyed by SKU and hold id) places,
  confirms, cancels, expires and removes one hold, arming its own `expiry`
  deadline at the same address. It sends nothing: it does not know who asked.
- **orders**, rooted on the order id: the tables `orders` and `lines`.
  `order` places an order (one hold request per line through the
  `hold_commands` outlet), takes replies, confirms all lines once every line
  is held, and on any refusal or lapse fails the order and releases every
  held or confirmed line, including grants that arrive late. The answer to
  `PlaceOrder` is owed until then: `Complete`, or the refusal
  `Unavailable(sku)`.

The link that joins them is in `src/reservations/bridge.gleam`. Run
`./run.sh` with the toolchain on PATH: build, format check,
`reservations_memory`, `reservations_probes`, then the migrations and
`squirrel check`, `reservations_postgres`, `reservations_erasure` and the audit
query against a disposable cluster.

## Erasing a customer across the link

Orders knows the customer, and inventory only the IDs of their orders, as hold
IDs. `src/reservations_erasure.gleam` does this, in this order:

1. Take down the customer's order IDs (`of_customer`) in the list of erasures.
   The rows that name them go next.
2. `RemoveOrder` for each. It is refused while inventory still owes a reply
   about a line. It deletes the order and has inventory remove its holds. A
   confirmed hold leaves with its goods, so the stock falls by them.
3. `runtime.erase` in orders, the sender, until nothing waits there. The first
   pass lists the two removals that inventory has not heard of yet.
4. `runtime.erase` in inventory, with the same order IDs.

Then no table of either database holds the name. A repeated order, a repeated
delivery and a hold request sent again answer `Erased`, and the other customer's
order and its stock are as they were.

- **Friction.** Only the application knows that a hold ID names a person. Folio
  cannot tell orders which other contexts have something of a customer.

## What held (evidence)

Five consecutive `./run.sh` runs exited 0. Per run: 54 to 69 serialization
failures in the server log, 0 deadlocks, 0 duplicate-key errors.

- **No oversubscription under concurrency.** The SKU's row counts what its
  holds take, and a placement reads that row and moves it. 96 processes
  place holds of 1 to 3 units, each on an instance of its own, on one SKU of
  stock 40: the placed quantity was exactly 40 in every run, 75 or 76 were
  refused `Oversubscribed(requested, available)`, the stored holds add up to
  the placed quantity, and no caller saw `Busy`. A second wave of 55 or 56
  concurrent confirmations, cancellations, new holds and stock changes ends
  with stock of 45 or 50 ≥ confirmed + held, while 40 runs of the audit query find
  the counter equal to the sum of the holds. The same test fails when the
  protection is taken away: with Folio's turns at `READ COMMITTED` it stops
  at `Constraint("skus_not_oversold")`, and without that `CHECK` as well it
  counts 52 units placed out of 40.
- **Confirm racing expiry has exactly one winner.** Of 30 confirmations ten
  are done before, and twenty, sent from 75 ms before the expiry to 20 ms after
  it, race the deadline the supervised runtime delivers: 21 to 23 confirmed on
  a calm machine and 10 to 19 in 56 runs on a busy one, the rest expired,
  never both, never neither, and each confirmation's outcome matches the
  stored status. Confirm, cancel and expire share the hold's address, so they
  serialize on one instance and confirm can disarm the deadline.
- **Handoff.** An order for two SKUs is confirmed in inventory; an order
  whose second SKU is refused releases the first hold; five lost
  acknowledgements after the receiver committed are redelivered under the
  same ID, each returns the outcome first recorded, and nothing is held
  twice. A hold that lapses between the two confirmations fails the order and
  releases the confirmed line: the refused confirmation tells orders. Three
  units of two are refused with a stop at each of the four transactions, the
  stock is untouched and the caller hears one refusal. A hold request delivered after its expiry is refused; a grant
  that arrives after its order failed is released at once.
- **Durability.** Fresh definitions reopen both schemas; every order, line
  and hold reads back as expected, nothing is due or quarantined, and
  `replay` reproduces a recorded order and hold.
- **Memory.** A fixed inventory schedule gives the listed answers; 300 explored
  schedules replay identically and keep confirmed + held within stock.
- **Both contexts in memory.** 500 explored schedules of three orders over the
  link, with repeated, reordered and cut-off deliveries: every order ends with
  all its holds or none, and a failed one gives its stock back before any clock
  moves. After each commit the answer that is owed says what the order says. In
  them all release a line, 358 see a hold expire, 147 get a late reply, and in
  34 a cancellation overtakes the confirmation of its hold, which is then
  refused. Two wrong decisions planted on purpose are found: an order that
  forgets its confirmed lines when it fails, by 21 of 100 seeds, and one that
  leaves a late grant to expire, by 42. The rule reads only what orders holds.
- **Two ports, one behaviour.** `src/reservations/scenario.gleam` holds one
  list of commands for each context, and `folio/conformance` compares the two
  stores after each: receipts, tables and queued work.
- **The audit finds a breach.** After the run, a write past the counter
  makes `audit.sql` name the SKU, its counter and its sum.

## Findings on written ports

### W1. Fixed here, unsafe for the next author: a number too large for its column passed in memory and faulted on PostgreSQL

`orders` accepted any positive quantity. A line of 2^70 units was
accepted in memory and `Error(Port("a parameter does not fit
int8"))` on PostgreSQL. The driver's check rightly stops the wrapped value, but
it runs in `save`, which cannot refuse, so a customer's bad number became a
fault: the caller got no durable answer, and a message carrying it would have
been counted and quarantined. The memory port has no column, so neither
`checked` nor a simulation shows it. The comparison of both stores does, for a
number that its commands try.

Both contexts now compare with `contract.most` in `decide`, as the documentation
of `port.wrote` asks: quantities, stock levels, expiry times, and the level that
a restock would make. What the holds take needs no bound of its own, because it
stays within the stock. The refusals are `InvalidLine`, `InvalidQuantity` and
`InvalidStock`, recorded and equal on both stores. The scenario tries the largest
number, one past it and a restock that would pass it, and has no exception left.

- An expiry past the column is refused as `InvalidQuantity` or `InvalidLine`. A
  refusal of its own would say it better, but it is another stored format, and
  so a new release.
- Nothing reminds an author of a new number. Proposal: offer the bound as a plain
  predicate it can call.

### W2. Unsafe: `checked` does not see the counter

`hold`'s state is the hold. The counter on the SKU's row is a fact to it, so
a `save` that forgets to move it still loads the evolved state, and
`runtime.checked` is satisfied. With that statement removed, the comparison
with the memory port stops at the next placement: it loaded 0 taken, and memory
2. The documentation of `checked` now says so: whatever `save` writes beside the state
needs a test and an audit of its own.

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

### W6. Fixed: a query shared by a turn and a screen could only fail with an opaque value

`load` and the application's own read of an order want the same function
(`read` in `orders.gleam`). `runtime.read` runs it outside a turn and answers
with a `Fault`, as a turn does. `inventory.stored` reads the SKU's row and its
holds in two queries, and they now agree with each other.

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

### R1. Fixed: the cross-context protocol could not be run in memory

An outlet had no receiver in memory, and a simulation held one store. The test
played the transport by hand and wrote out each message that `react` should have
published. Compensation, lost acknowledgements and late messages were proven only
on PostgreSQL, with real waits.

`bridge` is now one link, and `folio/simulation` runs it between the two
memory stores. What that changed here:

- A schedule is data. "A hold lapses between the two confirmations" is seven
  steps in `reservations_memory.gleam`, and needs no wait.
- The rules are written over both contexts at once, which no single store could
  state: an order has all its holds or none.
- **A rule at the end is not enough.** Orders must release a late grant at once.
  If it does not, the hold expires, and the end looks like an ordinary lapse. Only the rule `idle`, read while nothing is due, sees the
  order that still waits.
- The simulation finds no race and runs no SQL. The oversubscription and
  expiry races above stay on PostgreSQL.

### R2. Mostly fixed: a refusal cannot emit effects

`Refuse(reason)` carries no change and no effects, so `react` never runs and
inventory cannot publish "your hold was refused". The receiver of the orders
outlet therefore submitted twice, translated between the two, and made up the
reply's ID.

`link.request` does this now: `bridge` only says which reply each answer or
refusal is, and Folio makes the ID and repeats what was cut off. The compiler
checks both mappings against the two contracts. What stays:

- The command, the reply and the end of the request are three transactions.
  Between them inventory has decided and orders does not know. `orders` calls
  that `Requested`.
- Correlation is in the payload: the hold id is the order id so that the
  reply can find its order.
- Messages of one order may overtake each other, so orders handles `Granted`
  after `Failed`, and inventory a confirmation after its cancellation. The
  decisions express it, and the simulation finds a pairing that is handled
  wrongly. No rule here needs the messages in order.
- A link has no place for a test's faults. `reservations_postgres` keeps a
  receiver "not ready", or loses an acknowledgement, with a trigger that
  refuses one receipt. That is nearer to the real fault than a receiver that
  answers wrongly on purpose.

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
third. A link does the same with inventory's faults: four commands that
inventory could not take for up to 1.5 s gave 25 to 30 deferred deliveries a
run. The receiver cannot choose the delay.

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

### R8. Fixed: whoever places an order had to ask what became of it

`PlaceOrder` was accepted while the order was `Pending`, so its caller read the
order again until it ended. Orders also needed a second link for the news that a
hold had lapsed, and inventory kept a `reference` to its asker for that message
alone.

The answer is `Owe` now, and the turn that completes or fails the order
returns `Settle`. `runtime.settlement` gives a caller the end, and another
context that asked over a `link.request` would be sent it. The lapse needs no
message: orders hears of it from the refused confirmation. That took away the
outlet, its link, the event and the column, and a pair of messages that could
come in either order. The price: an order whose hold lapses while it still waits
for another line learns of it only when it confirms.

### R9. Fine

- **Expiry race.** Place, confirm, cancel and expire on one address keyed by
  `#(sku, hold)` made the race a non-issue: one instance, one serializable
  turn, disarm works.
- **Separate deployments.** Two databases, two pools, two `open`, one
  linked store and four `runtime.supervised` workers under one
  `static_supervisor`. `runtime.start` refuses a store with an unconnected
  outlet.
- **Deduplication.** Submitting under the outlet's ID is enough for the
  receiver to deduplicate, including after its own state changed.
- **Compensation** is ordinary decision logic (`fail` in `orders.gleam`). The
  change of an order lists the messages to send, because the decision knows
  which lines still hold stock.
- **Delivered deadlines.** `Expire` is a public address and must check the
  time again. `runtime.deliver` and the simulator return what a delivery
  recorded, so the memory runs assert it, decoded with the hold's codecs; a
  worker's event names the work item, not the hold, so the
  PostgreSQL race reads the holds back.

## Invariants and how they are enforced

| Invariant | Enforced by |
| --- | --- |
| confirmed + held ≤ stock | `admit` in both workflows, over a counter read in the serializable turn; a `CHECK` on the row |
| the counter is the sum of the holds | `save` of `hold`, the only writer of either; the audit query |
| a hold is on a known SKU, a line in a known order | the refusals `UnknownSku` and `UnknownOrder`; foreign keys |
| exactly one of confirm / expire wins | one instance per hold, serializable turn, disarm |
| a delivered message changes a receiver at most once | the outlet's stable ID submitted as the receiver's message ID |
| an order is all confirmed or all released | the orders decision; explored in memory, and shown on PostgreSQL |
| a hold request after expiry is refused | inventory compares `expires_at` with the turn's stamped `now` |
