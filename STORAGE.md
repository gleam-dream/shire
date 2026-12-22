# Writing ports

For the developer who writes a context's tables, queries and releases. The
[README](README.md#a-first-example) has a complete first context. This
document covers what that example leaves out: what to load, a rule over many
rows, sending to another context, a new release, and tests.

A **port** is how one workflow reaches its data. Folio owns the transaction
and eight tables in the context's schema (`folio_…`). You own every other table
there, its migrations and its queries. The rules for a port's author are at
the top of [`folio/port`](src/folio/port.gleam); read them first.

## What to load and what to save

- **State** is what this workflow changes. **Facts** are what it only reads. A
  workflow without facts returns `#(state, Nil)`. A workflow that keeps no
  data, because it only queues work or its receipt is all the record it needs,
  takes `port.none()`.
- **Load every row the decision relies on**, in the turn, through the
  handle given. PostgreSQL protects only what the turn's own transaction
  read. That includes a row that is absent and a count over many rows.
- **Say in the type what was not read.** In the README's example the fact is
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

## Integers

The driver alone writes an integer that does not fit as another number: 2^63
becomes −2^63. Folio puts a check for `int8`, `int4` and `int2` into the
driver, and such an integer fails before its statement is sent, alone or in an
array.

**The check is the node's, not the store's.** It holds for every `pog` pool that
starts after the application `folio`, also one that Folio never uses. A query of
yours outside a turn then answers `UnexpectedArgumentType` where it stored a
wrong number before.

It stands in the setting `modules` of the application `pg_types`, after the
modules that are already there. Those keep the types they take, except these
three. `runtime.open` refuses a pool that started before Folio, or on which
another module took one of the three: set such a module before Folio starts, or
leave the types to Folio. A pool reads the setting again whenever it connects,
so a module added later is found by the next `open` and not by a store that is
already open.

## What a failure in a port becomes

| What happened | The turn's result |
| --- | --- |
| SQLSTATE 40001, 40P01 or 55P03 (contention) | Tried again until the [limit](DESIGN.md#the-limit-of-a-call), then `Busy`. The same behind a `let assert`: Folio recognises the error. Two turns that lock rows in a circle usually end with 55P03: Folio waits 750 ms for a lock, and the server looks for a deadlock after a second. |
| A lost connection | Tried again until the limit, then `Busy`. While COMMIT is outstanding, `Uncertain`. |
| One attempt took five seconds | `Storage("57014")`, not tried again. If the call's limit came first, `Busy`. |
| A constraint, checked at once or at COMMIT | `Constraint(name)` |
| A constraint that the decision names with `workflow.Unless`, broken in `save` | Not a failure: the turn runs again once, and then [refuses](#a-rule-that-every-writer-must-keep) |
| Another SQLSTATE | `Storage(sqlstate)` |
| A wrong number of rows, an integer out of range, a value the driver cannot read or write | `Port(reason)` |
| A statement that neither reads nor writes rows: `COMMIT`, `ROLLBACK`, `BEGIN`, `SAVEPOINT`, `SET`, `LOCK TABLE`, `LISTEN` | `Port(reason)`. The transaction is rolled back, also after a `COMMIT`: a deferred key of Folio's refuses that. |
| A write in `load` whose rows are not all returned | `Port(reason)` |
| A row that does not decode | `Corrupt("sql row")` |
| A row that makes no sense, which `load` or `save` reports with `port.unexpected(reason)` | `Corrupt(…)` |
| Any other exception | Rolls back. `submit` raises it to its caller; a delivery ends with `CallbackFailed`. |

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
| `load` writes in a query that returns every row it wrote | A turn that refuses ends with `Port(reason)`, and nothing stays. One that accepts keeps the write: only `runtime.checked` finds it, in a test. Each query through `port.locking` hides one write, there or elsewhere in the same `load`. |
| A port keeps a handle and uses it later | It raises. A handle works only in the call of `load` or `save` that was given it. |
| It uses another connection | Not prevented. On a pool of one connection the turn is `Busy`, so test on one. |
| `decide` relies on a fact that `load` did not read | Not detected. Only a [race test](#a-race-test) shows it. |
| `save` writes something other than the evolved state | Not detected in production. `runtime.checked` finds it in a test. |

`test/port_check.gleam` runs the failures of the first table, and of the
second the first, the third to the fifth and the seventh. `examples/src/faults.gleam` cuts the
connection during COMMIT.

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
does not search. From which rate on it matters was not measured.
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

The trigger, its column and the constraint are yours, in your migration. Folio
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
  limit and takes none of a worker's five attempts. If the limit is over before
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
  tables, and Folio is given only the name.
- **A trigger that raises an error itself** must set `CONSTRAINT` and `DETAIL`.
  Without both the driver reports no constraint.
- **It is not a lock on the table.** `TRUNCATE` runs no row trigger, and the
  total then stays too high. A writer can still set the total itself. Schedule a
  query that compares it with the sum.

`consumers/ledger/run.sh` runs a port that forgets the total in two databases.
Without the trigger it breaks the limit, one turn after another and in a race.
With it, it is refused.

**Nothing makes a new workflow keep the rule.** Every workflow that can break
it must load the same total. Use one function for that read, a `CHECK` where
SQL can state the rule, and a scheduled query that finds a breach. The
inventory's `audit.sql` compares the counter with the sum; the ledger's
`over_limit.sql` lists the accounts above their limit.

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

Declare an outlet, `publish` to it from `react`, and join it to the other
context with `folio/link`. [`handoff.gleam`](examples/src/handoff.gleam) shows
`forward`, and [`bridge.gleam`](consumers/reservations/src/reservations/bridge.gleam)
shows `request`.

- **The two sides commit apart.** Until the reply comes, your context does not
  know what the other one decided. Give that a state of its own, such as
  `Requested`.
- **Messages have no order.** A reply may come after an event that says more.
  Refuse a message that changes nothing any more: a refusal is recorded and
  ends the delivery.
- **A mapping is pure and total.** It runs again on every attempt, and if it
  raises, the third attempt pauses the item.
- **A `request` may be owed its answer.** The delivery is done, and the reply
  comes [when the other context settles](#an-answer-that-comes-later).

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
  `folio_obligations` lets one turn do it. A `Settle` with nothing open ends as
  `Invalid("settlement")` and changes nothing, so the state must say whether
  the instance still owes, and `decide` must look: of an approval, a
  cancellation and a deadline that meet, the first ends it and the others
  refuse.
- **A deadline is yours.** Folio does not end what is owed for long. Arm a slot
  in the turn that owes, and settle with a refusal when it is due.
- **The receipt stays as it was.** The command's ID answers `Owed` for ever;
  `runtime.settlement(store, id, address)` says what became of it.
- **Whoever asked over a `link.request` is sent the reply.** The settling turn
  queues it, and the worker of the context that asked fetches it over the same
  link: the context that owed needs no way back. A request that is sent again
  after the settlement brings the answer at once.
- **A constraint can refuse a settlement.** With `Unless` around `Settle`, a
  broken constraint settles nothing, and the instance owes as before.

### A listener more, and one less

An outlet has one receiver. So each listener gets an outlet of its own, and the
worker serves each apart: one that is stopped, slow or new holds up no other. The
examples are from [`past_check.gleam`](test/past_check.gleam), where a shop tells
other contexts of its sales.

**To add one:**

1. Release the listener first, with its tables. Its rule must take what it
   already knows as a repeat and refuse it, by a key of the domain: it can hear
   of one sale as it happens and again as part of the past.
2. Declare the outlet, publish to it from `react`, and link it to
   `runtime.unopened(definition, pool)`. That
   [only adds](OPERATIONS.md#a-release-that-only-adds), but `react` has another
   result, so raise [`context.rules`](#when-only-a-rule-changes).
3. Wait until the last old node has stopped. An old node does not know the
   outlet, so what it decides goes past the new listener.
4. Send the past. It includes what the old nodes did.

**To send it the past**, take the rows of your own table, not the messages of
that time. Folio keeps no log to read again, and the rows say what holds now. A
workflow loads one row and publishes it to the outlet that the command names:

```gleam
decide: fn(sold, _, command: #(String, String), _) {
  case sold, list.key_find(outlets, command.0) {
    Some(total), Ok(_) -> workflow.Accept(Nil, total)
    _, _ -> workflow.Refuse(Nil)
  }
},
```

A command of the application goes through the table and submits one for each
row. The message ID is made of the listener and the row, so it may be stopped
and run again:

```gleam
fn send_past(shop: Shop, store: Store(Postgres), to: String, after: String) {
  let assert Ok(page) =
    runtime.read(store, fn(db) {
      use conn <- port.rows(db)
      pog.query("SELECT id FROM sales WHERE id > $1 ORDER BY id LIMIT 100")
      |> pog.parameter(pog.text(after))
      |> pog.returning(d.at([0], d.string))
      |> pog.execute(conn)
    })
  list.each(page, fn(sale) {
    insist(store, "past " <> to <> " " <> sale, shop.tell, #(to, sale))
  })
  case list.last(page) {
    Ok(last) -> send_past(shop, store, to, last)
    Error(Nil) -> Nil
  }
}
```

- The past and the present mix. **There is no order**: a row can arrive after a
  later message about the same thing. If rows change, send their version too, and
  let the listener refuse an older one.
- The past waits in the same outlet as the present, and delays it for this
  listener only. `runtime.queues` shows how much is left.
- Sending it a second time under the same IDs sends nothing. For a listener that
  lost its data use other IDs, such as `past 2 …`.

**To remove one**, take two releases:

1. Stop publishing to it, and keep the outlet and its link. Raise
   `context.rules`.
2. When the last old node has stopped and nothing waits in the outlet, paused
   items included, remove the outlet:

```gleam
fn drained(store: Store(Postgres), name: String) -> Bool {
  let assert Ok(queues) = runtime.queues(store)
  list.all(queues, fn(queued) {
    queued.pending == 0
    || { queued.queue != Outlet(name) && queued.queue != Unserved(name) }
  })
}
```

What is left when an outlet is removed too early is not lost, but no worker of
that release delivers it. `runtime.queues` shows it as `Unserved(name)`. Deploy a
release that has the outlet, or delete the rows as the owner. If the listener is
gone for good, connect a receiver that answers `Ok(Nil)` in the first release:
its items are then done without it.

### Two deployments, one receiver

Several deployments of one context may send to one receiver. An example is one
database for each customer, and one billing context for all. The ID that the
receiver gets is `folio:<schema>:<work item>`. The work item's ID comes from the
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
for. In the database a view, `folio_revision_<n>`, has the same number. The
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
gleam run -m folio/migration -- loans 2    # writes the release from 1 to 2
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
gleam run -m folio/migration -- loans beside notes
```

This writes a file that moves no revision. Its first line is
`-- folio:beside <why the code that runs now may go on beside this file>`.
Replace what is in the brackets with your reason, such as "the old code does
not name the table". A column that old code would leave at its default has no
such reason: write a release.

You can also put the line into a file you wrote yourself. It counts only above
the first statement of the up part.

### Checking every file

```sh
gleam run -m folio/migration -- check
```

Run it in CI. It needs no database, and fails unless every file in
`priv/migrations` is one of these:

- **Folio's own files for a schema**, `folio_<schema>_4` and `_5`, exactly as
  written.
- **A release**, named `release_<schema>_<revision>`. Each schema's numbers go
  up by one in the order of the stamps. Both parts start with the lines that
  the command wrote, so the down turns the revision back. Your own comments may
  stand between them.
- **A file with a reason** to go on beside running code. An untouched line, or
  one without a letter in it, is no reason.

It prints each schema's revision and every reason, for the reviewer. **It
cannot judge a reason**, and it does not compare the number in the code: `open`
does that. [A rehearsal](OPERATIONS.md#rehearsing-a-release-in-ci) finds a false
reason if the old code fails on the new tables.

It reads Cigogne's files only: `<14 digits>-<name>.sql` with the lines
`--- migration:up`, `--- migration:down` and `--- migration:end`, in the folder
`priv/migrations`. Any other file there is an error, as it is for Cigogne. For
another migration tool there is no check.

### When a message format changes

Commands, answers and refusals are stored as text, and a new codec meets the
old text. `formats` and `replies` in `examples/src/` change each on its own:

| Changed | An old ID, submitted again | Work already pending |
| --- | --- | --- |
| Command, wrapped by `codec.initial`, now `codec.upgrade` | its old outcome | delivered |
| Command, never wrapped | `ReusedId` | `Corrupt`, paused at the third failure |
| Answer or refusal, wrapped by `codec.initial`, now `codec.upgrade` | its old outcome, as `Previous` | not affected |
| Answer or refusal, and the old text does not read | `Corrupt` | not affected |
| Answer or refusal, and **the old text reads as something else** | **a wrong answer, undetected** | not affected |
| Key | `ReusedId` | delivered to a new instance; the old one's deadline is neither replaced nor cancelled |

So:

1. **Wrap every command, answer and refusal codec in `codec.initial(family,
   codec)` in the first release.** The first codec and the family's name fix
   its format.
2. To change one, use `codec.upgrade(family, old, next)`, and raise the
   revision, because old code cannot read the new messages. The type becomes
   `codec.Revision(old, new)`: old text decodes as `Previous(_)`, new text is
   `Current(_)`.
3. A caller that resubmits an old ID sends `Previous` with the original value.
   Otherwise it gets `ReusedId`.
4. For a codec that was never wrapped, write a `codec.custom` whose type
   remembers which form it read and writes that form back. A codec that turns
   the old form into the new one does not work: the text must come back byte
   for byte.
5. **Treat a key's format as permanent.** To change it, let every deadline run
   out first.

`codec.upgrade` expresses one step. There is no settled way to add a third
form.

`open` compares the formats with those recorded at the revision. Other formats
at the same number are `SchemaChanged`: the new number was forgotten. An
upgraded codec is another format. Only a `codec.custom` or `codec.map` that
writes other text under its old `format` stays unseen.

After a down, the old code reads its own receipts, but an ID that the newer
code answered in the new form is `Corrupt`.

`runtime.compare` lists the pending work that a definition cannot read back. It
works at any revision and without an open store, so ask the new code
[before the release](OPERATIONS.md#comparing-code-with-a-database).

## Testing

### One list of commands, both stores

A memory port is only worth its tests if it does what the PostgreSQL port does.
`folio/conformance` sends the same commands to both and reports the first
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
  from `now` is the same number on both sides, and one that a command carries
  has to lie where the database's clock is. `deliver(within:)` delivers the next
  item, and really waits for it.
- **State what may differ.** Memory accepts a number that a column does not
  hold, and what breaks a constraint that no `port.constrained` gives it. `only_postgres(step, fails:)` says that PostgreSQL alone ends a step,
  and with which fault. Both sides then go on from before it, so what the failed
  turn wrote must be gone. A difference that does not occur is reported as well.
  Two values that differ cannot be allowed: bring them to one form in the
  function that reads back.
- **Look at what each step came to.** `run` returns it. Two stores that fail
  alike agree.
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
- a message on its way out. An outlet's work is compared as it is queued, and
  stays queued. Submit the answer as a step.

Give it checked stores. The read after each `save` finds a `load` that reads its
own columns wrongly at once, and not only at the next turn. If the report is
that fault and you want to see the values, run it once unchecked.

An application that tests on PostgreSQL alone writes one port and needs none of
this.

### A simulation

`folio/simulation` runs one or several contexts in memory, joined by their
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

A failure comes back with a schedule from which no step can be left out, and
`schedule.show` prints it as code for a regression test. Count what the runs
met, as `reservations_memory.gleam` does, and plant a wrong decision once:
rules that never fail prove nothing.

**What it cannot show:** turns run one after another, so it finds no race
inside a turn, no contention, no `Busy` and no quarantine. It runs the memory
ports, so it says nothing about your SQL, its column types or its constraints.
Those need [both stores](#one-list-of-commands-both-stores) and a
[race test](#a-race-test). It refuses
two contexts of one name, so it does not show
[two deployments](#two-deployments-one-receiver) either.

### `runtime.checked`

Wrap the store in every test that runs a port. After each `save` the turn loads
again and ends with `Port(reason)` unless the state is the evolved one. Without
it a wrong `save` is silent. In production it would double the reads.

It does not see:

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

### An unreadable row

To see what one damaged row does, make it unreadable: `ALTER TABLE … ALTER …
DROP NOT NULL` and set the column to `NULL`, as `examples/src/faults.gleam`
does, or add a word to an enum type and store it, as
`examples/src/adversity_poison.gleam` does. The turns that load it end with
`Corrupt("sql row")`; all others work.
