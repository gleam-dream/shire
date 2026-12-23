# Storage, rules and workflow composition

[Shire](README.md) · [Architecture](DESIGN.md) · [Lending tutorial](TUTORIAL.md) · [API](SURFACE.md) · [Operations](OPERATIONS.md)

A **port** maps the state and facts of one workflow to the records of its
context. All workflows in a definition use the same storage mode. Opening
the definition gives them a common store. PostgreSQL uses one schema for the
context, with [eight Shire tables](DESIGN.md#shires-tables) alongside the
application tables. In memory, the application chooses a single Gleam value
for the context.

## Design a port from a decision

Start with a command and ask what could change the answer. Keep the
workflow's state and facts in domain types. A port can join, filter and
aggregate multiple tables. A codec instead converts a value to and from
a stable representation, for example a command in a receipt.

Consider two workflows that need the same invoices.

| Workflow | State and read-only facts | What the port should save |
| --- | --- | --- |
| Issue an invoice | The proposed invoice's current state, the customer's limit and open total | The new invoice and any maintained total in this transition |
| Collect a payment | The affected invoices, payment reference and allocation rules | Payment and allocations, the balances that changed and any maintained total |

Both can read the same tables through different Gleam types. Saving a
reconstructed customer record wholesale could overwrite a field that the
decision never meant to change. Read only the data the command needs and
write only the changes it owns. Keep supporting rows such as totals
consistent in the same turn. The [ledger](consumers/ledger/FRICTION.md#the-credit-limit)
shows how to exercise the shared rule under contention.

| Need | Use |
| --- | --- |
| State in a test | `port.memory` over a native value. Use [one factory for both stores](#one-factory-both-stores). |
| A relational projection | `port.postgres` with typed query results. Follow the [loan mapping](TUTORIAL.md#the-port). |
| A rule about absence, a count or a total | Load the predicate in the transaction. See [rules over many rows](#a-rule-over-many-rows) and [rules for every writer](#a-rule-that-every-writer-must-keep). |
| A read for a screen | [Read a snapshot](#reading-outside-a-turn). Reload decision facts in the turn. |
| A replayable record | `port.recorded` with state and fact codecs. Review the [evidence and retention cost](DESIGN.md#replay). |
| A recipient in another context | [Send a command or announce an event](#sending-to-another-context). Another context owns its own transaction. |
| A schema or message change | Plan [a new release](#a-new-release) and [test both stores](#testing). |

Read the [port contract](src/shire/port.gleam) before writing queries.
Shire controls the transaction. Your SQL determines which rows participate.

## What to load and what to save

- **State** is what this workflow changes. **Facts** are what it only reads. A
  workflow without facts returns `#(state, Nil)`. A workflow that keeps no
  data, because it only queues work or its receipt is all the record it needs,
  takes `port.none()`.
- **Load every row the decision relies on**, in the turn, through the
  handle given. PostgreSQL protects only what the turn's own transaction
  read. That includes a row that is absent and a count over many rows.
- **`load` is not given the time.** `decide` and `react` have it as `now`. If what
  to read depends on it, such as the approvals of this month, let the command name
  the month, and let `decide` refuse one that is not the month of `now`. A
  command that `react` sends or arms can take it from `now` there. Or load what
  covers every case, such as this year's totals by month, and let `decide`
  choose. Never ask a clock in `load`: it is another time than the turn's, and
  it differs when the turn runs again.
- **Say in the type what was not read.** In the lending example the fact is
  `Unread` when a book comes back, because a return does not look at the
  member.
- **`decide` bounds every number that a command brings.** `save` cannot
  refuse. A number that does not fit its column is a fault on PostgreSQL, so the
  caller gets no recorded answer. In memory it is accepted.
- **Compare `before` and `after`** where a command may leave the state as it
  was. Otherwise `save` writes a row for nothing, and the write can conflict
  with other turns.
- **Write several rows in one fixed order.** `port.each` writes rows of one
  table by key; the order of the tables is yours. Two turns that
  lock the same rows in different orders wait for each other. In
  `examples/src/stress.gleam`, transfers that wrote in no fixed order had a
  p95 of about 770 ms in two of three runs, against 14 ms.
- **A constraint is a backstop.** `decide` refuses, from what `load` returned.
  A turn that breaks a constraint ends with the fault `Constraint(name)` and
  records nothing, unless the decision
  [names it](#a-rule-that-every-writer-must-keep). Put a `CHECK` or a foreign key
  behind each rule that SQL can state: it catches the writer that forgot.
- **Pin a fact that another program changes** with `SELECT … FOR SHARE` in
  `load`, through `port.locking(db)`. **A port that locks in `load` without it
  still accepts, and fails when it refuses**, so look for `FOR SHARE` and
  `FOR UPDATE` when you upgrade. Call it for that one query, not for the whole of
  `load`, and lock with one statement in it: a SQL function that locks with two
  counts as one that wrote. A row that is there then cannot change until
  the turn commits. A row that is missing can still appear: for that the other
  program must write in a serializable transaction, or through a workflow. The application
  role needs `UPDATE` on that table. `examples/src/booking.gleam` pins a room
  this way. Between workflows this is rarely needed, because serializable
  turns already have an order.

`port.recorded(state:, facts:)` keeps what each turn loaded in its receipt, so
that `runtime.replay` can run the decision again later. The journal then grows
by the size of the state on every turn. Without it, a receipt still holds the
command, the time and the outcome.

### One change names a whole transition

`decide` returns one change, and `evolve`, `save` and `react` all read it. Make it
say everything that happens in this turn, once:

- **Use a record for what happens together.** Its fields cannot be left out.
- **Use a list only where the number of rows is open.**
- Use a variant for each kind of transition, not for each column.

```gleam
/// One change for the whole transition. The order and its total come to be
/// together, so they are fields of one record. An order has any number of
/// lines, so those are a list.
pub type Placed {
  Placed(order: String, total: Int, lines: List(Line))
}
```

A list of small changes, such as `[Created(id), Totalled(9), LineAdded(tea)]`,
could be returned without the total, or with two. Then `evolve`, `save` and every
reader of the trace has to think of cases that never happen.

## Integers

The driver alone writes an integer that does not fit as another number: 2^63
becomes −2^63. Shire puts a check for `int8`, `int4` and `int2` into the
driver, and such an integer fails before its statement is sent, alone or in an
array.

**The check is the node's, not the store's.** It holds for every `pog` pool that
starts after the application `shire`, also one that Shire never uses. A query of
yours outside a turn then answers `UnexpectedArgumentType` where it stored a
wrong number before.

It stands in the setting `modules` of the application `pg_types`, after the
modules that are already there. Those keep the types they take, except these
three. `runtime.open` refuses a pool that started before Shire, or on which
another module took one of the three: set such a module before Shire starts, or
leave the types to Shire. A pool reads the setting again whenever it connects,
so a module added later is found by the next `open` and not by a store that is
already open.

## What a failure in a port becomes

| What happened | The turn's result |
| --- | --- |
| SQLSTATE 40001, 40P01 or 55P03 (contention) | Tried again until the [limit](DESIGN.md#the-limit-of-a-call), then `Busy`. The same behind a `let assert` on the driver's error. Two turns that lock rows in a circle usually end with 55P03: Shire waits 750 ms for a lock, and the server looks for a deadlock after a second. |
| A lost connection | Tried again until the limit, then `Busy`. While COMMIT is outstanding, `Uncertain`. |
| One attempt took five seconds | `Storage("57014")`, not tried again. If the call's limit came first, `Busy`. |
| A constraint, checked at once or at COMMIT | `Constraint(name)` |
| A constraint that the decision names with `workflow.Unless`, broken in `save` | Not a failure: the turn runs again once, and then [refuses](#a-rule-that-every-writer-must-keep) |
| Another SQLSTATE | `Storage(sqlstate)` |
| A wrong number of rows, an integer out of range, a value the driver cannot read or write | `Port(reason)` |
| A statement that neither reads nor writes rows: `COMMIT`, `ROLLBACK`, `BEGIN`, `SAVEPOINT`, `SET`, `LOCK TABLE`, `LISTEN` | `Port(reason)`. The transaction is rolled back, also after a `COMMIT`: a deferred key of Shire's refuses that. |
| A write in `load` whose rows are not all returned | `Port(reason)` |
| A row that does not decode | `Corrupt("sql row")` |
| A row that makes no sense, which `load` or `save` reports with `port.unexpected(reason)` | `Corrupt("port: " <> reason)`. The [quarantine](OPERATIONS.md#quarantine-and-repair) keeps only `corrupt port`. |
| Any other exception | Rolls back. `submit` raises it to its caller with its stack; a delivery ends with `CallbackFailed`. So does a `let assert` on an error of your own that looks like one of the driver's, such as a variant `QueryTimeout`: Shire takes it for the driver's only if the transaction has failed or its connection is gone. |

None of these records anything: the message ID stays unused, except perhaps
after `Uncertain`. After the first failure of `rows`, `optional`, `one`, `wrote` or
`each`, nothing more is sent and the turn ends with that failure, even if the
port drops it or returns another. An error dropped inside one query function ends it with
`Storage("25P02")`.

Some mistakes the transaction cannot repair:

| Mistake | What happens |
| --- | --- |
| A query function uses its connection for more than one query, and commits or rolls back with a nested `pog.transaction` | The turn ends with `Port(reason)` and leaves no receipt, claim or queued work. **What that function writes afterwards commits by itself and stays**, unless the [pool is read-only by default](OPERATIONS.md#a-pool-that-only-turns-can-write-through). |
| It changes the session with `SELECT set_config(…, false)` or `SELECT pg_advisory_lock(…)::text` | Not detected. The setting or the lock stays on the pool's connection. |
| `load` writes in a query that returns every row it wrote | The write is kept if the turn accepts. See [below](#a-write-in-load). |
| A port keeps a handle and uses it later | It raises. A handle works only in the call of `load` or `save` that was given it. |
| It uses another connection | Not prevented. On a pool of one connection the turn is `Busy`, so test on one. |
| `decide` relies on a fact that `load` did not read | Not detected. Only a [race test](#a-race-test) shows it. |
| `save` writes something other than the evolved state | Not detected in production. `runtime.checked` finds it in a test. |

`test/port_check.gleam` runs the failures of the first table, and of the
second the first, the third to the fifth and the seventh. `examples/src/faults.gleam` cuts the
connection during COMMIT.

### A write in `load`

`load` has a handle that cannot write, but its SQL is yours. Shire does not read
it, so it can only look at what a transaction did. In production that costs
nothing, because it takes the answer from statements that the turn sends anyway.
A checked store asks the server's statistics around each `load`.

| `load` writes | In production | `runtime.checked` |
| --- | --- | --- |
| and the query returns fewer rows than it wrote | `Port(reason)` | `Port(reason)` |
| and the turn refuses | `Port(reason)`, and nothing is kept | the same |
| and the turn refuses, and a query through `port.locking` locked no row | **Not found, and kept**: one write for each such query | `Port(reason)` |
| and the turn accepts | **Not found, and kept** | `Port(reason)` |
| only when it runs after the `save` | It does not run then | `Port(reason)`, and what it did is taken back |

It makes no difference to a checked store whether the write is in the query, a
SQL function, a trigger, a partition or a cascade, or whether the role may read the
table. It needs PostgreSQL's setting `track_counts`, which is on unless somebody
turned it off, and ends with `Port(reason)` without it.

**Neither finds** what is no row of this database's tables: a sequence that `load`
moves, a setting or a lock that it leaves on the session, a row of a foreign
table behind `port.locking`, or anything it does on another connection. Keep these
out of `load` yourself.

So a wrong `load` can store something in production that no decision made. It is
committed or rolled back with its turn, as everything on the turn's connection is.

## A rule over many rows

A SKU's holds may not take more than its stock. A placement could sum the
holds. Instead the SKU's row carries the total, so a placement reads one row:

```sql
CREATE TABLE inventory.skus (
  sku text PRIMARY KEY,
  stock bigint NOT NULL,
  -- What the held and confirmed holds of this SKU take. A turn that changes a
  -- hold moves it, so a placement reads this row and not the holds.
  taken bigint NOT NULL DEFAULT 0,
  CONSTRAINT skus_not_oversold CHECK (taken >= 0 AND taken <= stock)
);
```

`load` returns the stock and what is taken as a fact, `decide` refuses a hold
that does not fit, and `save` moves the total by what the hold took before and
takes after:

```sql
UPDATE inventory.skus SET taken = taken + $2 WHERE sku = $1
```

[`inventory.gleam`](consumers/reservations/src/reservations/inventory.gleam)
is the whole context.

**Counter or sum?** On a small table PostgreSQL reads all of it to sum one
SKU's holds, and then turns on different SKUs conflict. With 8 workers on their
own SKUs the counter placed 3,530 holds a second with 0.5% tried again, the sum
1,245 with 5%. Sum where the path is quiet, as the
[ledger](consumers/ledger/src/ledger.gleam) does; count where it is busy.

**Who keeps such a rule?** Three things can, and an important rule has more than
one of them:

| Where | For | A new workflow that forgets it |
| --- | --- | --- |
| A function of the domain, which each `decide` calls | Every business rule: it gives the refusal and its numbers | breaks the rule, and nobody is told |
| A constraint | What SQL can state of one row, a key or a reference | is stopped |
| A total that a trigger keeps, with a constraint on it | A critical rule over many rows | is stopped |

The counter of `inventory` is of the first kind with a constraint behind it: a
workflow that writes a hold and forgets to move the counter passes.

## Keys of rows that many commands create

**Such a key should not sort by arrival.** A counter, a time in front, or a
UUID of version 7 puts all new rows at the end of the index, on one page. A
turn that looks its row up there and then adds it conflicts with every other
turn that does so at the same time, because PostgreSQL tracks the lookup by
page. The rows need not have anything in common, and the table's size does not
help.

Opening 1,000 accounts a second, with keys that sorted by arrival, left another
caller with a p95 of 587 ms (27 to 2,336 in five runs on a busy machine), and
27% of the flood ended `Busy`. With random keys it was 1.3 ms, and nothing was
`Busy`.

Use a random key, such as a UUID of version 4, or put a hash of the natural key
in front. If people need a number in order, keep it in a column that `load`
does not search. It matters from about 1,000 such commands a second: at 300
nothing was to be seen, and at 3,000 eight turns at once lost about a third of
their attempts, against 1% with a hash in front. The keys of instances and the
IDs of commands may sort by arrival: Shire's own index is spread.
[OPERATIONS](OPERATIONS.md#conflicts-between-turns-that-share-nothing) says how
the events show it.

**Updates do it too, right after a table was filled in bulk.** Its pages are
full, so an updated row moves to another page and gets a new index entry, beside
the keys that other turns have just looked up. Among 100,000 such rows with keys
in order, 2,500 unrelated updates a second lost 3 to 4% of their attempts, and
under 1% if the table had room: `ALTER TABLE … SET (fillfactor = 80)` before the
fill. Without it, at 1,400 a second, the first update of each row lost 2% and the
second under 1%: by then the pages have room.

## A rule that every writer must keep

An account of the [ledger](consumers/ledger/src/ledger.gleam) may not owe more
than its limit. Issuing, reopening and lowering the limit each load the total
and refuse. A fourth workflow could forget to. So the database counts too, for
every writer:

```sql
CREATE FUNCTION ledger.owed(i ledger.invoices) RETURNS bigint
  LANGUAGE sql IMMUTABLE
  RETURN CASE WHEN i.status = 'open' THEN i.amount_cents - i.paid_cents ELSE 0 END;
-- Take away what the old row owed, and add what the new one owes. An invoice
-- that moves touches two accounts, which it takes in one order.
CREATE FUNCTION ledger.keep_open_total() RETURNS trigger
  LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE moved record;
BEGIN
  FOR moved IN
    SELECT account, sum(cents)::bigint AS cents
    FROM (VALUES (OLD.account_id, -ledger.owed(OLD)), (NEW.account_id, ledger.owed(NEW)))
      AS t (account, cents)
    WHERE account IS NOT NULL
    GROUP BY account HAVING sum(cents) <> 0 ORDER BY account COLLATE "C"
  LOOP
    UPDATE ledger.accounts SET open_cents = open_cents + moved.cents
    WHERE id = moved.account;
  END LOOP;
  RETURN NULL;
END $$;
-- This waits for the turns that have written an invoice, and later ones wait
-- for this file. So the sums below miss nothing.
CREATE TRIGGER keep_open_total AFTER INSERT OR UPDATE OR DELETE ON ledger.invoices
  FOR EACH ROW EXECUTE FUNCTION ledger.keep_open_total();
UPDATE ledger.accounts SET open_cents = coalesce((
  SELECT sum(ledger.owed(i)) FROM ledger.invoices i WHERE i.account_id = accounts.id), 0);
ALTER TABLE ledger.accounts
  ADD CONSTRAINT accounts_within_limit CHECK (open_cents <= limit_cents);
```

The trigger, its column and the constraint are yours, in your migration. Shire
has no way to declare such a rule and needs none.

A workflow that breaks the constraint ends with the fault
`Constraint("accounts_within_limit")`: the rule holds, and a programmer has
something to repair. If it is a result that a caller should hear, the decision
says which refusal it is:

```gleam
Ok(_) ->
  workflow.Accept(amount, value)
  |> workflow.Unless(
    constraint: "accounts_within_limit",
    refusal: OverLimit(open, limits.limit),
  )
```

- **The turn first runs again, once.** Its snapshot may have been old: another
  turn took the room after this one read the total. On the new snapshot `decide`
  mostly sees that and refuses by itself, with the right numbers.
- **If the constraint breaks again**, the port forgot to read something. The
  `save` is undone, and the refusal is recorded in the same transaction. Nothing
  is saved or sent, a delivered item is consumed, and the same ID returns the
  refusal from then on.
- **The refusal says only what `load` read.** A `reopen` that forgets the total
  answers `OverLimit(0, 300)`.
- **It is one more run, not contention.** It has what is left of the call's
  limit and takes none of a worker's ten attempts. If the limit is over before
  it begins, the answer is `Busy`, and nothing was recorded.
- **The receipt names the constraint**, for `replay` and `compare`, which ask no
  table. Its [event](OPERATIONS.md#monitoring) ends with `RefusedBy(name)`.
- Several `Unless` may stand on one decision, for several constraints.

In memory, `port.constrained` gives a port the same constraint, as a function
over the whole value that names what is broken. Then a list of commands for
[both stores](#one-list-of-commands-both-stores) can hold the case.

What to know before you write such a trigger:

- **Cover every way to change the total**: an insert, an update, a delete, and a
  row that moves to another owner.
- **Update the totals in one order**, and write the detail before the total in
  every `save`, as the trigger does. A payment that wrote its account first
  could wait in a circle with a cancellation.
- **Count what is there in the same migration**, after the trigger is made.
  Creating it waits for the turns that wrote an invoice.
- **A deferred constraint cannot be named.** PostgreSQL checks it at COMMIT,
  after the receipt, so it stays a fault.
- **Give constraints names of their own.** PostgreSQL allows one name on two
  tables, and Shire is given only the name.
- **A trigger that raises an error itself** must set `CONSTRAINT` and `DETAIL`.
  Without both the driver reports no constraint.
- **It is not a lock on the table.** `TRUNCATE` runs no row trigger, and the
  total then stays too high. A writer can still set the total itself. Schedule a
  query that compares it with the sum.

`consumers/ledger/run.sh` runs a port that forgets the total in two databases.
Without the trigger it breaks the limit, one turn after another and in a race.
With it, it is refused.

**A new workflow must load the same total to refuse with the right numbers.**
Nothing makes it do that, so use one function for that read, let the
[factory](#one-factory-both-stores) put the rule on every port, and schedule a
query that finds a breach. The inventory's `audit.sql` compares the counter with the sum; the ledger's
`over_limit.sql` lists the accounts above their limit.

### One factory, both stores

Make a context in one function, and give it all its ports at once. The workflows,
their rules and formats are then written once, and a store cannot be opened with
half of them. The ledger's record has a field for each workflow:

```gleam
pub fn new(ports: Ports(mode)) -> Result(Ledger(mode), context.Problem) {
```

`ledger.new(postgres.ports())` is the application, and `ledger.new(memory.ports())`
its tests. `mode` keeps the two apart: a memory port among those of PostgreSQL
does not compile.

A rule that every writer must keep stands in one place on each side. On
PostgreSQL that is the constraint. In memory it is one function, which the
factory of the ports puts on each of them:

```gleam
pub fn ports() -> Ports(Memory(Books)) {
  let Ports(credit:, invoice:, payment:, collection:, reopen:, closing:) =
    unkept()
  Ports(
    credit: within_limits(credit),
    invoice: within_limits(invoice),
    payment: within_limits(payment),
    collection: within_limits(collection),
    reopen: within_limits(reopen),
    closing: within_limits(closing),
  )
}
```

```gleam
pub fn within_limits(
  port: Port(Memory(Books), c, s, f, d),
) -> Port(Memory(Books), c, s, f, d) {
  use books: Books <- port.constrained(port)
  let over = fn(book: Book) { policy.open_total(book) > book.account.limit }
  case list.any(dict.values(books), over) {
    True -> Error("accounts_within_limit")
    False -> Ok(Nil)
  }
}
```

A workflow more is a field more, and the ports of neither side compile until it
has its line there. **The compiler does not see a line without `within_limits`.** A test with a
writer that forgets the total does. `careless` in
[`ledger_postgres.gleam`](consumers/ledger/src/ledger_postgres.gleam) puts one in
place of `invoice` and issues two invoices that fit alone and not together:

| Where | What comes of the second |
| --- | --- |
| In memory, with the rule | `Constraint("accounts_within_limit")`, and nothing is saved |
| On PostgreSQL | the same |
| [Compared](#one-list-of-commands-both-stores), if one side's port forgets the total | The stores differ: one refuses, the other ends with the fault |
| Compared, if the memory port was not given the rule | The stores differ: memory accepts |

If both ports forget it in the same way, the two stores agree on the fault. So
look at what each step came to.

## Reading outside a turn

A plain query on your own pool is allowed, and is several times cheaper than
`runtime.read`.

`runtime.read(store, fn(db) { … })` runs your queries in one read-only
snapshot. It checks the release first, and tries again after contention or a
lost connection. Use it:

- where old code could meet the tables of a new release: the old node gets
  `SchemaChanged` instead of a wrong answer;
- where a lost connection should not reach the caller;
- where several queries must agree with each other.

## Sending to another context

There are two ways. An [event](#events-what-others-may-want-to-know) tells
whoever listens what happened. An outlet sends a request to one receiver: another
context, or [an outside service](#asking-an-outside-service). Both queue their
message in the turn's own transaction, and a worker delivers it.

### An outlet: a request to one context

Declare an outlet, `publish` to it from `react`, and join it to the other
context with `shire/link`. [`handoff.gleam`](examples/src/handoff.gleam) shows
`forward`, and [`bridge.gleam`](consumers/reservations/src/reservations/bridge.gleam)
shows `request`.

- **The two sides commit apart.** Until the reply comes, your context does not
  know what the other one decided. Give that a state of its own, such as
  `Requested`.
- **Messages have no order**, unless a rule [asks for one](#messages-that-keep-their-order).
  A reply may come after an event that says more. Refuse a message that changes
  nothing any more: a refusal is recorded and ends the delivery. The receipt here
  then says that it was refused, and not why.
- **A mapping is pure and total.** It runs again on every attempt, and if it
  raises, the third attempt pauses the item. You may change it, or the wording of
  a reply, in any release: what the other side has taken already it knows by the
  text that you published, and takes for a repeat.
- **A `request` may be owed its answer.** The delivery is done, and the reply
  comes [when the other context settles](#an-answer-that-comes-later).

### Asking an outside service

A payment is made by a service that is no Shire context. The workflow publishes
the order to an outlet, and a **receiver written by hand** calls the service. What
the service said comes back as a command of its own. From
[`asking.gleam`](examples/src/asking.gleam):

```gleam
fn receiver(
  service: Service,
  store: Store(Postgres),
  payments: Address(Command, Status, Problem),
) -> fn(String, Order, Timestamp) -> Result(Nil, Declined) {
  // The whole call has 5 seconds: 3 for the service, and 1.5 for this turn.
  let store = runtime.within(store, duration.milliseconds(1500))
  fn(id, order: Order, _now) {
    case service(id, order) {
      // Perhaps it paid. The next call has the same key.
      Error(reason) -> Error(RetryLater(reason))
      Ok(Later) -> Ok(Nil)
      Ok(Now(answer)) -> {
        let answered = Answered(order.payment, answer)
        case runtime.submit(store, id <> ":answer", payments, answered) {
          // Refused is recorded too: the webhook was first.
          Ok(_) -> Ok(Nil)
          Error(Busy)
          | Error(Uncertain)
          | Error(Standby)
          | Error(SchemaChanged)
          | Error(Storage("53" <> _)) ->
            Error(RetryLater("the answer is not recorded"))
          // Somebody has to look. The third time pauses the item.
          Error(fault) -> Error(Rejected(string.inspect(fault)))
        }
      }
    }
  }
}
```

The receiver gets the store as `runtime.open` gave it, and `connect` returns the
one for the worker:

```gleam
let assert Ok(store) = runtime.open(app.definition, pool)
let assert Ok(serving) =
  runtime.connect(
    store,
    app.bank,
    one_at_a_time_by: fn(order: Order) { order.payment },
    to: receiver(service(db), store, app.payments),
  )
```

- **Give the service the `id` as its key for repeats.** The receiver is called
  again after a crash or a lost answer, and the service must then pay nothing and
  **say the same again**. If it says "already done" instead, ask it for the first
  answer. Another answer under the same ID is `ReusedId`, and pauses the item.
- **Record the answer before `Ok(Nil)`**, under an ID made from the item's. After
  a crash in between, the repeat finds the receipt and changes nothing. A refusal
  from the service is an answer too: it is `Ok(Nil)`, not `Rejected`.
- **Everything fits into 5 seconds.** Then the call is killed and made again,
  without an end if the service is always slower. So give the HTTP client less
  than that, and leave time for the turn. A service that takes longer has to
  answer later.
- **Say what may run side by side** with `one_at_a_time_by`. With the payment as
  the name one slow call holds up nothing else, and up to 16 run at once
  ([Outlets](OPERATIONS.md#outlets)).
- **Give the wait a deadline.** Until the answer comes, the state is `Asked`. If
  none comes, the deadline makes it `Unknown`, and somebody asks the service. Do
  not take silence for a refusal: it may have paid. An answer that comes
  afterwards still counts.
- **If your caller waits for the answer**, `decide` returns
  [`Owe`](#an-answer-that-comes-later), and the turn that records it `Settle`.

**The answer comes by webhook.** The service takes the order (`Later`), and the
delivery is done. Hand the payment's name over with the order, so that the webhook
brings it back:

```gleam
fn webhook(
  store: Store(Postgres),
  payments: Address(Command, Status, Problem),
  event: String,
  payment: String,
  answer: Answer,
) -> Int {
  let answered = Answered(payment, answer)
  case runtime.submit(store, "bank:" <> event, payments, answered) {
    // Refused is recorded too, and the service need not send it again.
    Ok(_) -> 200
    Error(_) -> 503
  }
}
```

- **Check its signature first.** Whoever can call the address can say that
  something was paid.
- **The ID is the service's own for this message**, the same when it is sent
  again. Then a repeat changes nothing.
- **Answer 200 only after `submit` has returned `Ok`.** After any other status the
  service sends it again. A fault that does not pass by itself is in the
  [`Called` events](OPERATIONS.md#events).
- **Expect both ways, and any order.** The webhook can arrive while the receiver
  still waits, and some services answer both ways. The first answer is recorded,
  and `decide` refuses the second. The payment itself is always there: the
  receiver is called only after its turn has committed.

In memory and in a [simulation](#a-simulation) no receiver runs. Submit the
answers there as commands of their own.

### Messages that keep their order

The messages of one turn arrive in any order, also two for one instance. Where
one makes no sense before another, `react` says so. From
[`ordered.gleam`](examples/src/ordered.gleam):

```gleam
workflow.in_order([
  workflow.send(print, #(id, "opened")),
  workflow.send(print, #(id, "balance")),
  workflow.send(print, #(id, "closed")),
]),
```

- **Each goes once the one before it is gone from the queue**: delivered, which
  it also is if its receiver refused it, or discarded by an operator. That
  holds after a retry, a crash and a resume, and with any number of workers.
- **One that cannot be delivered holds back those after it**, for as long as it
  is postponed or paused. So put into a list only what needs the order. Nothing
  else waits: no other list, and no other message of the turn.
- **It takes what `send` and `publish` give**, for one receiver or several. A
  deadline, a `disarm` or an event does not compile there.
- **It orders the messages of one turn.** Two turns have two lists. If those need
  an order, let the message carry a number, and let the receiver refuse an old
  one. What a receiver sends on is not part of the list either.
- **A receiver written by hand** may get a message again after the one that
  follows it: if its call took longer than 5 seconds and went on, or after
  `runtime.send_again`. It deduplicates by the ID, as always. Over a link a
  repeat changes nothing.

A [simulation](#a-simulation) delivers in every order that is allowed. So it
finds a rule that relies on an order and did not ask for it.

### A chain of many turns

A workflow that sends to itself, or two that send to each other, would run for
ever if nothing ended them. So each message carries how many turns led to it
without a wait, and one that more than 100 led to is not delivered: it is paused
with the reason [`chain of more than 100 turns`](OPERATIONS.md#a-chain-without-an-end).
A submitted command begins at 0. A message, a reply, an event and its copies each
count one more, also over a link.

**A deadline that lies after its turn begins at 0 again.** So a long piece of work
that is done step by step waits a moment at each:

```gleam
workflow.arm(
  next,
  step.command + 1,
  due: timestamp.add(now, duration.milliseconds(1)),
),
```

It then has no end that Shire knows of, so `react` must have one. Other work gets
its turn in between. If the steps do not need each other, send them all from one
turn instead: that is a chain of one.

A receiver written by hand that submits to a Shire context begins at 0 there, so a
circle through one is not found.

### An answer that comes later

An order is complete once inventory has confirmed each line. Until then `decide`
returns `Owe`, and the turn that ends the order returns `Settle`
([`orders.gleam`](consumers/reservations/src/reservations/orders.gleam)):

```gleam
case status {
  Complete -> workflow.Settle(Ok(status), status, Put(change))
  Failed if current.status != Failed ->
    workflow.Settle(Error(Unavailable(sku)), status, Put(change))
  Pending | Confirming | Failed ->
    workflow.Accept(status, Put(change))
}
```

The first value is the answer, or the refusal, of every command that this
instance owes; the others are those of `Accept`, for the command that ends it.
`Put` is a write of this consumer: the other one deletes an order.

- **An instance settles all that it owes, once.** The table
  `shire_obligations` lets one turn do it. A `Settle` with nothing open ends as
  `Invalid("settlement of <workflow>")` and changes nothing, so the state must say whether
  the instance still owes, and `decide` must look: of an approval, a
  cancellation and a deadline that meet, the first ends it and the others
  refuse.
- **A deadline is yours.** Shire does not end what is owed for long. Arm one
  in the turn that owes, and settle with a refusal when it is due.
- **The receipt stays as it was.** The command's ID answers `Owed` for ever;
  `runtime.settlement(store, id, address)` says what became of it.
- **Whoever asked over a `link.request` is sent the reply.** The settling turn
  queues it, and the worker of the context that asked fetches it over the same
  link: the context that owed needs no way back. A request that is sent again
  after the settlement brings the answer at once.
- **A constraint can refuse a settlement.** With `Unless` around `Settle`, a
  broken constraint settles nothing, and the instance owes as before.

### Events: what others may want to know

A context **announces an event** once, and does not know who listens. Each
listener subscribes where the application connects its contexts, and gets a copy
of its own. The pieces are from
[`announced.gleam`](examples/src/announced.gleam). In the context:

```gleam
event.declare(
  shop,
  "order_placed",
  command: placed_codec(),
  key: fn(placed) { placed.order },
)
```

```gleam
react: fn(step, _) { [event.announce(placed, step.change)] },
```

Beside it, one link for each listener:

```gleam
event.subscribe(placed, "billing", to: billing.take, command: fn(placed) {
  #(placed.order, placed.total)
}),
event.subscribe(placed, "shipping", to: shipping.take, command: fn(placed) {
  #(placed.order, list.map(placed.lines, fn(line) { line.sku }))
}),
```

**Which one to use:**

| | Event | Outlet |
| --- | --- | --- |
| It says | what happened | what one receiver shall do |
| Who receives it | any number of contexts, or none | one, and the worker does not start without it |
| An answer | none | `link.request` brings it back |
| A listener more | a link | a request that is part of the sender's rules |
| Another system, not in Shire | no | a receiver, with `runtime.connect` |

**The key says which occurrence it is, for ever.** An event's ID follows from it,
so what is announced and what is [imported](#the-past-of-a-new-listener) later is
one event.

- What happens once to a thing has the thing's ID: the order, for "order
  placed". What can happen again needs more, such as the address and its
  version, for "address changed".
- It must follow from what your tables keep. An import makes it again from a row.
- Two events with one key are a mistake. If one turn announces both, or the first
  still waits to be copied, the turn fails with `ReusedId`. Later the turn
  commits, the copying of the second goes to the quarantine as `reused id`, and
  nobody hears of it. The same event again is no second one, also in one turn.

**From which event on a listener is served.** The first `runtime.link` that names
a subscriber writes a row in the sender's database. Every event whose copying
begins after that commit reaches the listener. So:

- every event that is announced after it, whichever node copies it, also one of
  an older release that does not know the listener;
- an event that was announced before it and still waited to be copied;
- **not** an event that was copied before, or was being copied at that moment.
  The import brings those.

**What is not promised:**

- **No order**, neither between two events nor between two listeners. If a later
  event changes what an earlier one said, send a version, and let the listener
  refuse an older one.
- The listener knows of it later than the sender. Between two contexts of Shire
  each copy has its effect once; what a listener does outside its database can
  happen twice.
- Nothing is kept to be read again. An event that nobody hears ends with a
  receipt `unheard` and the telemetry event `Unheard`.
- A listener's refusal does not come back. It is a receipt there.

#### A listener more

1. Release the listener's context with its tables.
2. Add its link to the sender's connections. That is all. It
   [only adds](OPERATIONS.md#a-release-that-only-adds): no rule of the sender
   changes, so its `context.rules` stays, and old nodes may run on.
3. Import the past, if the listener needs it.

A second name for an address that hears the event already is refused at the start
with `Invalid`, because it would hear everything twice. The refusal gives the name
to keep. `event.subscribe_again` is for one event that means two commands to that
listener.

**The name is for ever**, as an outlet's is, also after the subscription has
ended. Its queue and the IDs of its copies have it. So a sender that is
[restored](OPERATIONS.md#a-sender-of-events) from before the subscription makes the
same IDs again, and the listener knows them.

#### A listener at another address

The subscription goes to the context and the workflow that it began with. A link of
the same name to another address is refused at the start with `Invalid`: by mistake,
one listener would get what is meant for another. If the listener has moved:

1. Let an operator run `event.retarget(store, link, to: other)`, with the link of the
   new release and the store that it gives to `runtime.link`.
2. Release the new link. Until the last old node has stopped, both addresses are
   served: an old node may start again, and sends to the address that it knows.

What waits goes to the address of the node that takes it. **A copy that is under way
at that moment can reach both addresses**, and two contexts do not know what the other
has. If that matters, stop the old nodes before the new ones start, and look at what
failed last: an old node that lost its connection may have delivered it.

An address that a subscription has or had is not free for another one, unless
`event.subscribe_again` says that twice is meant.

**An address does not say which deployment.** It is the names of a context and a
workflow, and two databases of one listener's context have the same. So if both are to
hear the event, give each a subscriber's name of its own, the second with
`event.subscribe_again`. And a link that is given the wrong one of the two databases
is not refused: that one gets the copies. Check which database `to:` leads to. The
same is so for an [outlet](#an-outlet-to-another-address).

#### The past of a new listener

`event.import_past` takes it from your own tables, not from the messages of that
time: the rows say what holds now.

```gleam
event.import_past(new, w.selling.placed, "loyalty", shop.past(10))
```

It asks for a page after a page. Read with the `Db` that you are given, in a fixed
order ([`shop.gleam`](test/shop.gleam)):

```gleam
fn(db, after: Option(Order)) {
  let after = option.map(after, fn(order) { order.id }) |> option.unwrap("")
  port.rows(db, fn(conn) {
    pog.query(
      "SELECT id, total FROM orders WHERE id > $1::text ORDER BY id LIMIT "
      <> int.to_string(size),
    )
    |> pog.parameter(pog.text(after))
    |> pog.returning({
      use id <- d.field(0, d.string)
      use total <- d.field(1, d.int)
      d.success(Order(id, total))
    })
    |> pog.execute(conn)
  })
}
```

- Call it **after** the link has subscribed. Then nothing falls between the past
  and the present.
- It may run beside turns and workers, be stopped, and be run again. An event
  that came live too is one with the imported one, also if the row has changed
  since: the first that was queued counts.
- It waits in the listener's own queue and delays no other.
- It does not repeat what the listener has had. For one that lost its data, see
  [`send_again`](OPERATIONS.md#subscribers).

#### A listener less

A subscription ends only by hand. Taking the link out of the code, or stopping
the listener, does not end it: copies wait for it, and
[`event.overview`](OPERATIONS.md#subscribers) shows since when.

1. Let an operator run `event.unsubscribe(store, event, "loyalty")`. No event is
   copied for it from then on, and an old node that still has the link does not
   bring it back.
2. Let its queue run out, or delete what waits with `event.discard`. If the
   subscription begins again meanwhile, the discard stops with `Obsolete`.
3. Take the link out of the code.

`event.resubscribe` begins it again from that moment, and an import closes the gap.

#### From an outlet to an event

Do it in one release: `react` announces the event where it published to the
outlet, the receiver subscribes to the event, and the outlet stays with its link.
Give the event **another name** than the outlet, and raise
[`context.rules`](#when-only-a-rule-changes). Each turn then tells the receiver
one way: an old node by the outlet, a new one by the event. When the last old node
has stopped, take [the outlet out](#an-outlet-less).

An import for that receiver would bring it all again, under new IDs. Do that only
if its rule knows by a key of the domain what it has.

### An outlet to another address

The link of an outlet is for ever, as the name of a subscriber is: the address, and
whether an answer comes back. Another one is refused at the start with `Invalid`,
because the new address would not know what the old one has taken, and nobody would
fetch the answers that the old one still owes. In the release that needs it:

1. Declare a new outlet with a name that the context has not had, link it to the
   new address, and publish there. The old outlet and its link stay.
2. Take the [old one out](#an-outlet-less).

A restored database may be from before the first link. Then the next start writes it
again.

### An outlet less

Take two releases. For request links, plan a drain on **both sides**.
A sender can have the answer while its responder still has the queued
copy, for example after `send_again`.

1. Stop publishing to it, and keep the outlet and its link. Raise
   `context.rules`.
2. When the last old node has stopped, nothing waits in the outlet, paused
   items included, and each of its requests [has its
   answer](OPERATIONS.md#requests-without-an-answer), check the responder too.
   Keep the link and worker active until the responder has no open obligation
   for this sender and no pending or paused `Reply` for the link. Check
   `runtime.queues` there. Only then remove the outlet.

The [local check](test/past_check.gleam) below covers the sender's side only.
After a clock change or a change from a manual receiver, reconcile the actual
requests with the responder even when this check succeeds.

```gleam
fn drained(store: Store(Postgres), name: String, outlet: Outlet(c)) -> Bool {
  let assert Ok(queues) = runtime.queues(store)
  let assert Ok(unanswered) = runtime.unanswered(store, outlet)
  let gone =
    list.all(queues, fn(queued) {
      queued.pending == 0 || queued.queue != Outlet(name)
    })
  gone && unanswered == []
}
```

What is left when an outlet is removed too early is not lost, but no worker of
that release delivers it. `runtime.queues` shows it as `Unserved(name)`. Deploy a
release that has the outlet, or delete the rows as the owner. An answer that comes
after the link has gone waits in the other context, because nobody fetches it.

If the listener is gone for good, connect a receiver that answers `Ok(Nil)` in the
first release: its items are then done without it. Requests that have no answer by
then get it from you, as OPERATIONS.md says.

The row in `shire_links` stays, and with it the name: an outlet that is declared
under it later goes to the old address, or is refused.

### Two deployments, one receiver

Several deployments of one context may send to one receiver. An example is one
database for each customer, and one billing context for all. The ID that the
receiver gets is `shire:<schema>:<work item>`. The work item's ID comes from the
message ID that queued it, from the effect's position, and from an identity
that the first `open` gave the database. So two deployments that both use the
message ID `order-1` send two IDs, and the receiver takes both commands.

The identity also says which deployment a late reply is for. It stays with the
database, also when a backup takes its place. A
**copy** that runs beside its original has the same one, and
[must be detached](OPERATIONS.md#a-copy-beside-the-original) before it sends.

Work that stays inside the context has no identity in its ID, so a memory store
gives it the same one.

## A new release

`context.revision(n)` names the release of the tables that the code is written
for. In the database a view, `shire_revision_<n>`, has the same number. The
release's migration renames that view, and from its commit every node of the
old release is refused.

### When to raise the revision

Raise it **when the old code must not write beside the new**: a new column that
the old code would leave at its default, a changed column type, a changed
message format. For another change of a rule it is
[your choice](#when-only-a-rule-changes).

A new workflow, an index, or a table that no old code needs takes no new
revision. Its migration goes [beside running code](#a-file-beside-running-code);
apply it before the nodes that need it start. `open` does not check your
tables: if you forget, the first turn that needs the table fails with
`Storage("42P01")`.

Never use a number again for other tables. If you change only the number in
the code, or only the view, `open` refuses. If you forget both, old and new
code run side by side. [The check](#checking-every-file) finds that when there
is a migration file, and
[the comparison](OPERATIONS.md#comparing-code-with-a-database) when a rule of a
recorded port changed.

### When only a rule changes

`decide`, `evolve` or `react` comes to another result, and the tables and
formats stay as they are. If old nodes may decide by the old rule until they
stop, raise the rules' number, which starts at 0 and needs no migration:

    context.revision(4) |> context.rules(1)

If they may not, raise the revision, and the old nodes are refused.

`open` does not look at the number, and nodes with different numbers serve side
by side. It is there for the reviewer who reads the change, and in each receipt:
`runtime.replay` and `runtime.compare` decide a turn again only under its own
number. So a rule that changed without one is found, and one that says so is
not reported. After a new revision the number may start at 0 again.

### Writing the migration

```sh
gleam run -m shire/migration -- loans 2    # writes the release from 1 to 2
```

Add your changes under the marked lines, and undo them in the `down` part.

- **Keep the rename first, and keep the two limits.** Turns wait while the file
  runs. With the rename last, a turn in flight could commit a row that a
  copied table misses.
- **Keep it short.** A statement may take 4 seconds, and Cigogne gives 5
  seconds to all the files it applies together. A large copy runs
  [before the release](OPERATIONS.md#copying-a-large-table).
- **Do not edit a file after it was applied.** Cigogne compares its hash and
  refuses.
- **Stamp the file again when you rebase.** Cigogne applies a file older than
  the last one applied, but a down undoes the file with the newest stamp.

[OPERATIONS.md](OPERATIONS.md#releases) has the steps of a deployment.

### A file beside running code

```sh
gleam run -m shire/migration -- loans beside notes
```

This writes a file that moves no revision. Its first line is
`-- shire:beside <why the code that runs now may go on beside this file>`.
Replace what is in the brackets with your reason, such as "the old code does
not name the table". A column that old code would leave at its default has no
such reason: write a release.

You can also put the line into a file you wrote yourself. It counts only above
the first statement of the up part.

### Checking every file

```sh
gleam run -m shire/migration -- check
```

Run it in CI. It needs no database, and fails unless every file in
`priv/migrations` is one of these:

- **Shire's own file for a schema**, `shire_<schema>_1`, exactly as written.
- **A release**, named `release_<schema>_<revision>`. Each schema's numbers go
  up by one in the order of the stamps. Both parts start with the lines that
  the command wrote, so the down turns the revision back. Only whole lines that
  start with `--` may stand between them: no `/* … */`, and no comment behind a
  statement.
- **A file with a reason** to go on beside running code. An untouched line, or
  one without a letter in it, is no reason.

It prints each schema's revision and every reason, for the reviewer. **It
cannot judge a reason**, and it does not compare the number in the code: `open`
does that. **It reads the lines that the command wrote, and looks for another
rename of the revision. It reads no other SQL**: a file that drops the view and
creates another, holds a `COMMIT` or lifts the limits passes. [A rehearsal](OPERATIONS.md#rehearsing-a-release-in-ci) finds a false
reason if the old code fails on the new tables.

It reads Cigogne's files only: `<14 digits>-<name>.sql` with the lines
`--- migration:up`, `--- migration:down` and `--- migration:end`, in the folder
`priv/migrations`. Any other file there is an error, as it is for Cigogne. For
another migration tool there is no check.

### When a message format changes

Commands, answers and refusals are stored as text, and a new codec meets the
old text. In the first release, wrap each of their codecs in
`codec.initial(family, codec)`. Then change them in one of two ways.

**First choice: a new case beside the old one.** `Submit(claim, amount)` needs a
purpose. Leave it as it is, and add a case to the type and to the
`codec.variants` or `codec.enum` inside the same `codec.initial`. From
[`new_case.gleam`](examples/src/new_case.gleam):

```gleam
let submit =
  codec.variant("submit", codec.pair(codec.text, codec.integer), fn(c) {
    Submit(c.0, c.1)
  })
let check = codec.variant("check", codec.text, Check)
let remind = codec.variant("remind", codec.text, Remind)
let submit_for =
  codec.variant(
    "submit for",
    codec.pair(codec.text, codec.pair(codec.integer, codec.text)),
    fn(c) {
      let #(claim, #(amount, purpose)) = c
      SubmitFor(claim, amount, purpose)
    },
  )
```

- **Raise the revision.** Old code cannot read the new case.
- **Nothing else moves.** The old cases are written as before. So an old ID has
  its old outcome, and old messages, deadlines and requests in an outlet arrive.
  Callers of the other cases stay as they are, and the next release can add
  another case.
- **Keep the old case**, and its rule in `decide`, for as long as somebody may
  retry an old ID or an old message waits. Never give its tag to something else.

**Second choice: `codec.upgrade(family, old, next)`**, for a text that is no list
of cases, such as an answer that was an integer, or for one case that must keep
its name and get another payload. It takes the place of the `codec.initial` with
the same family and the same first codec. For the payload of one case that is a
`codec.initial` around that payload, so it must have been there in the first
release. Raise the revision here too.

The type becomes `codec.Revision(old, new)`: old text decodes as `Previous(_)`,
new text is `Current(_)`, and every caller has to say which it means. It is one
step: there is no third form. Nor can `next` take a new case later: a text that
was written as `Current` would not be read any more.

`formats` and `replies` in `examples/src/` change each format on its own:

| Changed | An old ID, submitted again | Work already pending |
| --- | --- | --- |
| Command, answer or refusal, with a new case | its old outcome | delivered |
| Command, or the payload of a case, wrapped by `codec.initial`, now `codec.upgrade` | its old outcome, if it is sent as `Previous` | delivered |
| Command, never wrapped | `ReusedId` | `Corrupt`, paused at the third failure |
| Answer or refusal, wrapped by `codec.initial`, now `codec.upgrade` | its old outcome, as `Previous` | delivered |
| Answer or refusal, and the old text does not read | `Corrupt` | a late reply: `Corrupt`, paused at the third failure |
| Answer or refusal, and **the old text reads as something else** | **a wrong answer, undetected** | a late reply: **a wrong answer, undetected** |
| Key | `ReusedId` | delivered to a new instance; the old one's deadline is neither replaced nor cancelled |

- **For a command that was never wrapped and is no list of cases**, write a
  `codec.custom` whose type remembers which form it read and writes that form
  back. A codec that turns the old form into the new one does not work: the text
  must come back byte for byte.
- **Treat a key's format as permanent.** Before a change, drain deadlines,
  pending commands and open obligations under the old identity. A settlement
  looks up obligations by the encoded instance owner. Reaching the same
  application row under a new key cannot settle the old debt.
- **A late reply waits with the answer's text in it.** `runtime.compare` does not
  look at it. Let the replies drain before a release that changes how an answer
  or a refusal is written without `codec.initial`.
- **What the second column says of a command and of a key is for callers.** A
  message that comes again over a link has its old outcome there too, because it is
  known by the text that its sender published. What it says of an answer holds
  for both.

#### A client that retries across the release

A browser sends a request again, and the server cannot know which release took
its ID. **Submit the new form. On `ReusedId`, submit the old one**, built from the
same request:

```gleam
case submit(SubmitFor(claim, amount, purpose)) {
  // The older release may have taken this ID, with the command it knew.
  Error(error.ReusedId) -> submit(Submit(claim, amount))
  done -> done
}
```

If the old release took it, the second call returns that outcome. If somebody
else's request has the ID, it is `ReusedId` again, and that is the answer. Never
the other way round: the old form first would record every new request in it.
With `codec.upgrade` it is `Current` first and then `Previous`. Keep the second
call for as long as a client may retry. A request that still has the old form,
from a page that was open during the release, is submitted as the old case.

#### What `open` and `compare` see

`open` compares the formats with those recorded at the revision. Other formats
at the same number are `SchemaChanged`: the new number was forgotten. A codec
with a new case is another format, and so is an upgraded one. Only a
`codec.custom` or `codec.map` that writes other text under its old `format` stays
unseen.

After a down, the old code reads its own receipts, but an ID that the newer
code answered in the new form is `Corrupt`.

`runtime.compare` lists the pending work that a definition cannot read back. It
works at any revision and without an open store, so ask the new code
[before the release](OPERATIONS.md#comparing-code-with-a-database).

## Testing

### One list of commands, both stores

**Bound the queue in these tests.** Conformance examines the first 1,000
queued items. It looks for an eligible local delivery within that page.
A thousand earlier outlet items can hide a later local command, and a
predecessor outside the page can hide an ordering dependency. Assert the
expected outcome and final rows. Test large backlogs with real workers.

A memory port is only worth its tests if it does what the PostgreSQL port does.
`shire/conformance` sends the same commands to both and reports the first
difference. Write the commands once, with what each must come to:

```gleam
#(call("s3", inv.stock, Restock("S", 0)), "refused InvalidStock"),
#(call("s4", inv.stock, Restock("S", 3)), "accepted 3"),
// The restock fits the column, and the new level does not.
#(call("past", inv.stock, Restock("S", most)), "refused InvalidStock"),
#(call("s5", inv.stock, Restock("S", 2)), "accepted 5"),
```

Then give each side its store, a function that reads back all that the
application keeps, and the list, made with that side's addresses:

```gleam
let #(steps, outcomes) = list.unzip(scenario.holds(w.inv, due))
let #(same, _) = list.unzip(scenario.holds(inv, due))
conformance.run(
  postgres: conformance.side(w.stock, fn(_) { sku(w, "S") }, steps),
  memory: conformance.side(modelled(inv.definition), shelf, same),
)
|> came_to(outcomes)
```

After each step these must be equal: the state and facts that a `recorded` port
loaded, the outcome or the fault, the whole receipt, what was read back, and
the queued work with its due times. The report names the step, both sides and
the steps before it. This one is of a `save` that forgets to move the total:

```text
the stores differ at s7: Place("S", "h1", "", 1, 1797906275756)
the facts it loaded
  PostgreSQL: (shelf, 5, 0)
  memory:     (shelf, 5, 2)
the steps before it
  …
  s6: Place("S", "h1", "", 2, 1797906275756) -> accepted Placed(3)
```

- **Time is compared too.** PostgreSQL runs a step first, and memory then runs
  it at the time that PostgreSQL gave the turn. So a deadline that a rule counts
  from `now` is the same on both sides, and one that a command carries
  has to lie where the database's clock is. `deliver(within:)` delivers the next
  item, and really waits for it. **So make a long wait a parameter of the function
  that builds the context**: seven days in production, and a second in this test.
  In memory and in a simulation the clock is yours, and seven days pass at once.
- **State what may differ.** Memory accepts a number that a column does not
  hold, and what breaks a constraint that no `port.constrained` gives it. `only_postgres(step, fails:)` says that PostgreSQL alone ends a step,
  and with which fault. Both sides then go on from before it, so what the failed
  turn wrote must be gone. A difference that does not occur is reported as well.
  Two values that differ cannot be allowed: bring them to one form in the
  function that reads back.
- **Look at what each step came to.** `run` returns it. Two stores that fail
  alike agree. A delivery comes to the decoded answer, `accepted Placed(3)`, while
  `runtime.deliver` returns it as encoded text, which `codec.decode` reads.
- **Cover the edges yourself.** It sees only the commands it is given: the
  largest number, and one past it; a sum that passes the column although each
  amount fits; one key twice in a command; an empty list and one out of order; a
  value that is there and then absent.

It does not see:

- a mistake that both ports share, or one in the rules. The outcomes beside the
  commands are for those;
- a fact of a port that is not `recorded`, until it changes an outcome;
- a race, a deadlock, a damaged row or a lost connection. Memory has none of
  them. Those need a [race test](#a-race-test) and an
  [unreadable row](#an-unreadable-row);
- a turn that takes too long, unless PostgreSQL is too slow in this very run.
  Memory has no limit, and PostgreSQL ends a turn after 5 seconds with
  `Storage("57014")`. One turn that queued 60,000 messages did so, and 30,000
  took half of it, with the server on the same machine;
- a message on its way out. An outlet's work is compared as it is queued, and
  stays queued. Submit the answer as a step.

Give it checked stores. The read after each `save` finds a `load` that reads its
own columns wrongly at once, and not only at the next turn. If the report is
that fault and you want to see the values, run it once unchecked.

An application that tests on PostgreSQL alone writes one port and needs none of
this.

### A simulation

`shire/simulation` runs one or several contexts in memory, joined by their
links. A seed chooses which call or delivery commits next, which one is
repeated or stops between two commits, and when a clock moves. `handoff.gleam`
declares two contexts, with the balances of both people as the rule:

```gleam
let assert Ok(sim) =
  simulation.new(
    world: World(set.new(), dict.new()),
    contexts: [
      simulation.context(runtime.memory(awards.program, set.new()), fn(w, s) {
        World(..w, given: runtime.data(s))
      }),
      simulation.context(
        runtime.memory(bank.program, bank.no_books()),
        fn(w, s) { World(..w, balances: runtime.data(s).balances) },
      ),
    ],
    links: [pays(awards, bank)],
    calls: list.map(people, fn(who) {
      simulation.call(who, awards.grant, who)
    }),
    always: every(_, fn(balance) { balance <= 10 }, " was paid twice"),
    idle: fn(_) { Ok(Nil) },
    settled: every(_, fn(balance) { balance == 10 }, " was not paid"),
  )
```

- `always` is checked after every commit, `settled` when no work is left.
- `idle` is checked when nothing is due, so that only time or a new call could
  change something. Use it for what must happen at once: an order that fails
  must give its stock back then, and not when the hold expires. A rule at the
  end cannot tell the two apart.

A new simulation can start from stores with a history. Queued replies and
copies for an absent context wait. Check the initial world explicitly before
advancing time. A schedule starting with `Settle` can advance to a future
deadline before checking `idle`, concealing a violation the deadline repairs.
Include explicit submissions for reused IDs. Random exploration can consider
an ID already present in the store to have been tried.

When a reply mapping raises, the failure trace can omit the recipient's
earlier commit in that action. Use a `Cut` immediately after the receiver
to inspect that state. An explicit run can propagate the exception.

A failure found by `simulation.explore` includes a reduced schedule, and
`schedule.show` prints it as code for a regression test. Count what the runs
met, as `reservations_memory.gleam` does, and plant a wrong decision once:
rules that never fail prove nothing.

**What it cannot show:** turns run one after another, so it finds no race
inside a turn, no contention, no `Busy` and no quarantine. It accepts a turn that
PostgreSQL cannot finish in 5 seconds. It runs the memory ports, so it says
nothing about your SQL, its column types or its constraints. Those need
[both stores](#one-list-of-commands-both-stores) and a [race test](#a-race-test).
It refuses two contexts of one name, so it does not show
[two deployments](#two-deployments-one-receiver) either.

### `runtime.checked`

Wrap the store in every test that runs a port. After each `save` the turn loads
again and ends with `Port(reason)` unless the state is the evolved one. Without
it a wrong `save` is silent. What this second `load` does to the database is taken
back. A `load` that wrote a row ends the turn too:
[what is found where](#a-write-in-load). It also runs `key`, `decide`, `evolve` and `react`
twice, and ends with `Port("react of order gave something else the second time")`
if the two runs differ, as they do when one draws a random number. In production it
would double the reads and the rules.

It does not see:

- a rule that is not pure and gives the same twice, such as one that reads a clock
  in whole seconds, or writes to a log;
- a fact that `load` missed or read wrongly. The
  [comparison of both stores](#one-list-of-commands-both-stores) does;
- a mistake that `load` and `save` share;
- a write that `load` does not read back, such as two swapped amounts that no
  state holds, or the counter above. A `CHECK`, or the query that compares the
  counter with the sum, finds it;
- in memory, a wrong `evolve`, when `save` stores `after` as it is;
- a race.

### A race test

Each rule over shared rows needs one concurrent test: two turns that each fit
but together break the rule. Hold the first after its `load`, commit the
second, then release the first. It must run again and refuse.

To hold a turn, export the port's `load` and `save`, or a function that takes
the read to replace, and let the test build its own port from them. `race` in
[`adversity_capacity.gleam`](examples/src/adversity_capacity.gleam) is the
model.

**On a small database such a test can pass although `load` reads the fact
outside the turn.** PostgreSQL tracks an index lookup by page. Every turn looks
its ID up in the journal and adds its receipt there, and a small journal is a
few pages. So two concurrent turns often conflict, one runs again, and its second
load sees the other's commit. In a large journal they seldom conflict, and the
rule breaks. The same happens in your own small tables. A race test therefore needs:

1. a **control**: the same schedule with the fact read on another connection.
   It must break the rule. Until it does, the test proves nothing;
2. if the control does not break it, rows between the two turns' keys: 100,000
   receipts whose message IDs sort between theirs, because the journal keeps IDs
   in 256 parts, and a few thousand rows between theirs in your table. `spread`
   in `examples/src/installed.gleam` does this for the journal;
3. the real port on the same data, which must keep the rule.

A crowd of concurrent turns does not replace the control.

**The control is for a rule whose turns write different rows**, such as one that
sums the holds. A [counter](#a-rule-over-many-rows) has none: both turns write the
counter's row, so PostgreSQL makes the second run again whatever `load` read, and
no control breaks the rule. The race test still has to pass. What can go wrong
there is a writer that forgets the counter. So compare the counter with the sum
of the rows after each command that changes one, a cancellation and a deadline
included. A turn that only reads the counter and writes elsewhere does need the
control.

### An unreadable row

To see what one damaged row does, make it unreadable: `ALTER TABLE … ALTER …
DROP NOT NULL` and set the column to `NULL`, as `examples/src/faults.gleam`
does, or add a word to an enum type and store it, as
`examples/src/adversity_poison.gleam` does. The turns that load it end with
`Corrupt("sql row")`; all others work.
