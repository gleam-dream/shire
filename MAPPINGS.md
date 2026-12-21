# One decision, three ways to store its state

Run `cd examples && gleam run -m billing` for the memory demonstration. Run `./scripts/check` from the library directory for PostgreSQL, concurrency and compiler tests. The working example is [billing.gleam](examples/src/billing.gleam).

## Start with the smallest case

A rule may use an ordinary application type, including variants and nested data. Here the command is a new line of text and an empty command locks the draft. The state requires no codec, column declarations or dictionary.

```gleam
import folio
import folio/codec
import folio/mapping

type Draft {
  Editing(List(String))
  Locked(List(String))
}

pub fn main() {
  let ctx = folio.rootless("editor")
  let edit = folio.apart(
    ctx, "edit", codec.unit, fn(_) { Nil },
    codec.text, codec.unit, codec.text,
  )
  let rule = folio.rule(
    decide: fn(state, _, command, _) {
      case state, command {
        Locked(_), _ -> folio.Refuse("locked")
        Editing(lines), "" -> folio.Accept(Nil, Locked(lines))
        Editing(lines), line -> folio.Accept(Nil, Editing([line, ..lines]))
      }
    },
    evolve: fn(_, next) { next },
    react: fn(_, _, _) { [] },
  )
  let machine = folio.projected(edit, rule, mapping.whole())
  let assert Ok(start) = folio.native(ctx, Editing([]), [machine])
  let assert Ok(#(s, folio.Accepted(Nil))) =
    folio.submit(start, "write", 0, edit, "Once upon a time")
  let assert Ok(#(s, folio.Accepted(Nil))) =
    folio.submit(s, "lock", 1, edit, "")
  let assert Ok(#(_, folio.Refused("locked"))) =
    folio.submit(s, "late", 2, edit, "Another line")
  Nil
}
```

The endpoint still has codecs for messages, replies and refusals. The same envelope and receipt protocol applies to every representation. See [the timer test](test/mapping_test.gleam) for an example with delayed work, lost replies, duplicate delivery and a branch from an earlier snapshot.

## One context can have several views

In the billing example the issuer sees a customer balance and the invoice list. Collections sees a balance and a single optional invoice. The editor sees only the optional invoice. All three rules are pure and can be run by `folio.evaluate`.

| Representation | Where the state lives | Which part a payment changes |
| --- | --- | --- |
| Native | One immutable `Portfolio` containing customer `Billing` values | Replace the selected customer inside a new portfolio snapshot |
| Named columns | One parent row and several invoice rows | Update the balance and the selected invoice's paid flag |
| Keyed JSON | One JSON document per customer | Replace that customer's document |

Folio has **two storage engines**. Native projections run in memory. Both column and document programs run on the memory reference interpreter and on PostgreSQL. The example installs the two durable layouts in separate schemas. They are alternatives for the same business data. Moving a live deployment between them requires a data migration.

### Native

Define a view over one customer with `mapping.native(project:, save:)`. Lift it to all customers with `mapping.focus`. This composes typed functions that locate and replace the chosen customer. The key is derived once for that operation. `folio.native` requires all projections to share a model type. Each projection can expose independent state, facts, change and command types.

The entire model is a native Gleam value retained by typed closures. No cast or state encoder is involved. A successful turn binds the projections to the next snapshot. A duplicate returns the old receipt without advancing the model. A refused turn skips save. The caller must carry forward the returned store.

Native replay retains an in-process verification closure per receipt. It recomputes the plan from the original model and checks the result, effects and full next model by equality. Use deterministic, equality-comparable domain data. The JSON audit shows envelope and effect information but has no serialized native row observations. Old snapshots can retain significant memory. The native backend is for tests and simulation. `folio.inspect` reads declared relations. Use domain commands to observe the native model.

### Relational

`mapping.rows` composes a loader, a projection and a save function. Its bundle can have any type. It is private to this mapping. The payment mapping is equivalent to the following fragment from the example.

```gleam
let collections = mapping.rows(
  load: fn(c: Payment) {
    use balance <- data.read(data.get(balances, c.0))
    use invoice <- data.read(data.get(data.within(invoices, c.0), c.1))
    data.yield(#(balance, invoice))
  },
  project: fn(rows) {
    #(Collections(option.unwrap(data.value(rows.0), 0), data.value(rows.1)), Nil)
  },
  save: fn(rows, next: Collections, line) {
    [data.put(rows.0, next.balance), data.put(rows.1, line)]
  },
)
let machine = folio.mapped(pay, pay_rule(), collections)
```

The loaded bundle stays in a closure. Save sees the original cells, the evolved state and the domain change. The machine only sees the projected values. A range read records the predicate, even if empty. Insertion still requires a point cell for the missing key. Each transaction retry reconstructs the bundle, and the runtime rejects writes from a different attempt.

`data.records` declares a named primary key. `data.children` groups rows by a foreign key to a parent records table. `columns.pair` composes fields. `columns.map` converts a product of fields into a domain type and back. The example creates tables equivalent to the following abbreviated DDL.

```sql
CREATE TABLE customers (
  customer_id text PRIMARY KEY,
  balance_cents bigint NOT NULL
);
CREATE TABLE invoices (
  customer_id text REFERENCES customers DEFERRABLE INITIALLY DEFERRED,
  invoice_id text,
  title text NOT NULL,
  cents bigint NOT NULL,
  paid boolean NOT NULL,
  PRIMARY KEY (customer_id, invoice_id)
);
```

The generated key columns use C collation. Reads transport the fields as a tuple of strings for canonical journaling. Durable columns retain the declared SQL types. The interpreter compares old and new field values and sends only changed columns in an UPDATE. A no-op update produces no SQL write. PostgreSQL may still serialize two updates to the same row. In [the race test](examples/src/faults.gleam) two turns read the same old row and then contend. The loser must reconsider on fresh facts. A trigger fails the test if either update includes the amount.

### Document

The same one-customer native mapping also works through `mapping.document`. Give it a table whose value type is `Billing`, a key extractor and an initial value. The context supplies a JSON codec for the aggregate. The adapter reads one stamped cell and proposes replacement through that same cell. On PostgreSQL this uses a key/value table with a text payload. It needs no new transaction machinery.

A document read sees the whole customer. Two unrelated invoices for that customer may now contend, and one corrupt document blocks every projection of that customer. Prefer smaller named records where independent updates or selective recovery matter.

## Limits worth testing in a real application

- The named-column vocabulary covers text keys, a single optional parent grouping key, and non-null text, signed bigint and boolean fields. It generates tables and checks declared shape changes on open. Nullable fields, arbitrary joins during a load, adoption of existing schemas and general schema migrations remain outside this experiment.
- Projection functions are application code. The compiler checks their types and Folio checks row authority. Neither proves that a projection includes every relevant fact, that its save preserves unrelated data, or that two independent mappings are equivalent.
- Align domain limits across representations. A native integer can exceed bigint, an aggregate codec may accept characters forbidden in a database column, and lists may have different ordering. Choose canonical ordering and validate domain bounds in shared rules where these matter.
- The memory interpreter can run the actual relational mapping. Use that for constraint and trace tests. Use native projection tests to explore domain behavior. Use PostgreSQL for real races and failures.
- A future independent key/value engine would have to atomically commit its domain writes, pending work, receipt and any incoming acknowledgement. A document codec by itself does not establish those guarantees.
