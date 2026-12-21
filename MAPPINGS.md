# One decision, several ways to store its state

A rule sees ordinary Gleam types: its state, its facts, its command and its
change. A mapping (`storage.Mapping`, in
[`folio/storage`](src/folio/storage.gleam)) connects those types to
storage. It loads rows, projects them into state and facts, and turns the
evolved state and the change into writes. The rule never sees rows or
cells.

| Representation | Where the state lives | Entry points | Stores |
| --- | --- | --- | --- |
| Named columns | One typed column per field; child rows grouped under a parent | `columns`, `storage.records`, `storage.children`, `storage.rows` | Memory and PostgreSQL |
| Keyed value | One encoded value per key | `storage.table`, `storage.value`, `storage.rows` | Memory and PostgreSQL |
| Document | One encoded aggregate per key, often JSON | `storage.table` with a document codec, `storage.document` | Memory and PostgreSQL |

They are alternatives for the same data. Moving a live deployment from one
to another needs a data migration; Folio does not provide one.
[`examples/src/billing.gleam`](examples/src/billing.gleam) runs the same
three rules over named columns and documents and compares their outcomes
over 200 seeded schedules. Run it with
`cd examples && gleam run -m billing`.

## Named columns

`folio/columns` ([source](src/folio/columns.gleam)) declares non-null typed
fields: `columns.text`, `columns.integer` (`bigint`), `columns.boolean` and
`columns.enum` (a text column holding one of a closed set of payload-free
variants). `columns.pair` combines fields and `columns.map` converts the
product to and from your own type. From the ledger consumer
([`consumers/ledger/src/ledger/wire.gleam`](consumers/ledger/src/ledger/wire.gleam)):

```gleam
pub fn invoice_fields() -> Fields(Invoice) {
  columns.pair(
    columns.pair(columns.integer("amount_cents"), columns.integer("paid_cents")),
    columns.pair(
      columns.integer("due_at"),
      columns.pair(
        columns.enum("status", statuses),
        columns.enum("stage", stages),
      ),
    ),
  )
  |> columns.map(
    fn(p) {
      let #(#(amount, paid), #(due, #(status, stage))) = p
      Ok(Invoice(amount, paid, due, status, stage))
    },
    fn(i: Invoice) { #(#(i.amount, i.paid), #(i.due, #(i.status, i.stage))) },
  )
}
```

with `const statuses = [#("open", Open), #("paid", Paid), #("cancelled", Cancelled)]`.
Each variant and its tag are written once. The tags are part of the table's
recorded shape, so renaming or adding one is a contract change. A value that
is not in the list cannot round-trip, and its write is refused before it
commits. The build function of `columns.map` can refuse a combination with
`Error(Nil)`; reading such a row is `Corrupt`.

`storage.records(ctx, name, key_column:, fields:)` declares a table with a
named text primary key. `storage.children(ctx, name, parent:,
group_column:, key_column:, fields:)` declares rows grouped under a records
table's key. Each declaration registers the table and returns the builder
beside it. From
[`consumers/ledger/src/ledger.gleam`](consumers/ledger/src/ledger.gleam):

```gleam
let #(ctx, accounts) =
  storage.records(
    ctx,
    "accounts",
    key_column: "account_id",
    fields: wire.account_fields(),
  )
let #(ctx, invoices) =
  storage.children(
    ctx,
    "invoices",
    group_column: "account_id",
    parent: accounts,
    key_column: "invoice_id",
    fields: wire.invoice_fields(),
  )
```

`migrate` creates the tables below. Key columns use the `C` collation, every
column is `NOT NULL`, and the reference is a deferred foreign key, so a turn
may write a child before its parent:

```sql
CREATE TABLE accounts (
  account_id text COLLATE "C" NOT NULL,
  limit_cents bigint NOT NULL,
  credit_cents bigint NOT NULL,
  PRIMARY KEY (account_id)
);
CREATE TABLE invoices (
  account_id text COLLATE "C" NOT NULL,
  invoice_id text COLLATE "C" NOT NULL,
  amount_cents bigint NOT NULL,
  paid_cents bigint NOT NULL,
  due_at bigint NOT NULL,
  status text NOT NULL,
  stage text NOT NULL,
  PRIMARY KEY (account_id, invoice_id)
);
ALTER TABLE invoices ADD CONSTRAINT folio_fk_invoices FOREIGN KEY (account_id)
  REFERENCES accounts DEFERRABLE INITIALLY DEFERRED;
```

A table's type carries its kind: `Whole(Record)` for `records`,
`Whole(Keyed)` for `table` and `references`, and `Slice` for one group
selected with `data.within`. The parent of a child table must be a whole
records table, so a key-value table or a group, and with it a child of a
child, does not compile. A parent declared on another builder is
`InvalidParent(table)` at build. A key name that repeats a field name is
`Duplicate`.

`storage.rows(load:, project:, save:)` reconstructs a decision from any
bundle of reads. `data.within(groups, key)` selects one group. The ledger's
credit workflow reads the account cell and its whole invoice group, bounded
by `data.at_most`:

```gleam
fn standing(
  accounts: storage.Table(storage.Whole(storage.Record), String, Account),
  invoices: storage.Groups(String, String, Invoice),
  account: String,
) -> data.Read(#(data.Cell(Account), Int)) {
  use cell <- data.read(data.get(accounts, account))
  use rows <- data.read(data.at_most(
    data.within(invoices, account),
    history_limit,
  ))
  data.yield(#(cell, policy.open_total(list.map(rows, fn(row) { row.1 }))))
}
```

```gleam
let crediting =
  workflow.define(
    credit,
    storage.rows(
      load: fn(c: CreditCommand) { standing(accounts, invoices, c.account) },
      project: fn(rows) { #(data.value(rows.0), rows.1) },
      save: fn(rows, _, account) { [data.put(rows.0, account)] },
    ),
    decide: decide_credit,
    evolve: fn(_, account) { Some(account) },
    react: fn(_, _, _) { [] },
  )
```

The bundle stays inside the mapping. `save` receives the original bundle,
the evolved state and the change, and returns writes: `data.put(cell, value)`
or `data.remove(cell)`. A write is accepted only through a cell read in the
same attempt; each retry runs `load` again. A whole-group read records the
predicate, even when the group is empty, so a concurrent insert into it
conflicts.

### Writable child sets

When a workflow writes a set of child rows whose keys it learns only from
the group itself or from the command, read the group with `data.cells`,
which takes a `Slice`.
It is the same whole-group read as `data.all`, and it also carries write
authority over every key of the group, present or absent: because the
read records the group's predicate, inserting an absent key is as safe as
through a point cell for it.

- `data.entries(cells)` gives the rows read, in canonical key order.
- `data.upsert(cells, rows)` returns one write per row whose value differs
  from the one read, inserting rows whose key was absent. Rows equal to
  what was read produce no write. A key listed twice is always written
  twice, so the turn fails with `DuplicateWrite` rather than picking one.
- `data.delete(cells, key)` removes a row of the group.

The writes carry the attempt that read the group, so cells kept from an
earlier attempt fail with `StaleWrite`; a key its codec or the 512-byte
bound refuses is `Invalid`. There is no "changed but not loaded" case to
handle. From the reservations consumer's orders workflow
([`consumers/reservations/src/reservations/orders.gleam`](consumers/reservations/src/reservations/orders.gleam)),
whose change carries the order row and only the lines that changed:

```gleam
storage.rows(
  load: fn(c: OrderCommand) {
    use order_cell <- data.read(data.get(orders, c.order))
    use line_cells <- data.map(data.cells(data.within(lines, c.order)))
    Bundle(order_cell, line_cells)
  },
  project: fn(b: Bundle) {
    #(View(data.value(b.order), data.entries(b.lines)), Nil)
  },
  save: fn(b: Bundle, _, change: Change) {
    [
      data.put(b.order, change.order),
      ..data.upsert(b.lines, change.lines)
    ]
  },
)
```

`data.cells` reads the whole group like `data.all`; it has no bound, so
use it for groups that stay small, such as an order's lines.
[`test/cells_check.gleam`](test/cells_check.gleam) runs concurrent inserts
of distinct new lines into one order on PostgreSQL and checks that the
group read alone keeps each order within its capacity.

On PostgreSQL an update sends only the columns that changed, and an update
that changes nothing writes nothing. Two turns that change different
columns of one row can still conflict; the loser decides again on fresh
reads. `examples/src/faults.gleam` races a title edit against a payment on
the same invoice and checks, with a trigger, that neither update named the
amount column.

Reads carry the fields as a JSON array of strings for the journal and the
memory store. PostgreSQL stores each field in its own typed column.

## Keyed values

`storage.table(ctx, name, key_codec, value_codec)` stores one encoded value
per key in a `bucket`, `item`, `value` text table. `storage.value(table,
key, initial)` is the mapping for a workflow whose state is that one value,
starting at `initial` when absent; it writes the evolved state. The first
example in the [README](README.md#a-first-example) uses it.
`data.reader(table)` gives other code a read-only view of a value.

A codec ([`folio/codec`](src/folio/codec.gleam)) is opaque: a format name
with an encoding. The format name is part of the recorded shape and of an
address's contract. `codec.format`, `codec.encode` and `codec.decode`
expose what the engine does with it: `encode` returns only an encoding that
decodes back to the same value, and `decode` accepts only the canonical
encoding, so `decode` is also how a caller reads a recorded answer or
refusal. `codec.text`, `codec.integer`, `codec.boolean`, `codec.unit`,
`codec.pair` and `codec.enum` are provided, with three that compose any
codec:

| Codec | Format | Encoding |
| --- | --- | --- |
| `codec.list(item)` | `list.<item format>` | each element's encoding in base64url without padding, followed by `.`: `[]` is empty, `["a", "b"]` of text is `YQ.Yg.` |
| `codec.option(item)` | `option.<item format>` | `none`, or `some.` followed by the item's encoding |
| `codec.variants(cases, encode)` | `variants.` and a JSON array of `[tag, payload format]` pairs in listed order | the tag, then `.` and the payload's encoding unless that is empty: `lapsed`, `not_held.expired` |

`codec.variants` encodes a custom type whose cases carry payloads. Declare
each case once with `codec.variant(tag, payload_codec, build)` or
`codec.constant(tag, value)`, list it with `codec.case_of`, and tag each
value in one exhaustive `case`. The compiler checks that the encoder
covers every constructor, and the decoder is derived from the listed
cases, so no case is written twice. From
[`consumers/reservations/src/reservations/contract.gleam`](consumers/reservations/src/reservations/contract.gleam):

```gleam
pub fn hold_answer() -> Codec(HoldAnswer) {
  let placed = codec.variant("placed", codec.integer, Placed)
  let now = codec.variant("now", status(), Now)
  codec.variants([codec.case_of(placed), codec.case_of(now)], fn(a) {
    case a {
      Placed(available) -> codec.tag(placed, available)
      Now(status) -> codec.tag(now, status)
    }
  })
}
```

Renaming, adding, removing or reordering a case, or changing a payload
codec, changes the format, and with it the table's shape or the address's
contract. What the types cannot check fails the round-trip check and is
refused before anything is written: a value tagged with a case that is not
listed, a tag that repeats an earlier one, a tag containing `.`, and a
value of `codec.enum` outside its list, including inside a list, an option
or another variant. A record with one constructor is a `codec.variants`
with one case. A recursive type has no finite format and needs a
hand-written codec.

`codec.initial` and `codec.upgrade` version a command format (see
[OPERATIONS.md](OPERATIONS.md#version-evolution)). For an encoding the
combinators cannot express, `codec.map(base, format:, into:, from:)`
writes a type as a base codec does under its own format name, and
`codec.custom(format:, encode:, decode:)` takes the two functions directly.
Either must round-trip: every value Folio encodes is decoded and compared
before it is used, and every stored value must re-encode to the same text.

## Documents

`storage.document(table, key:, initial:, project:, save:)` stores each
aggregate as one encoded value in a keyed table whose value codec encodes
the whole aggregate. It reads one cell, starting at `initial` when absent;
`project(document, command)` gives the decision's state and facts, and
`save(document, command, next, change)` the next document, which replaces
the whole value on an accepted or owed decision. From
[`examples/src/billing.gleam`](examples/src/billing.gleam):

```gleam
let #(docs_ctx, docs) =
  storage.table(ctx, "accounts", codec.text, document_codec())
let empty = Billing(0, [])
let assert Ok(documents) =
  docs_ctx
  |> context.workflow(define(
    issue,
    storage.document(
      docs,
      key: fn(c: Issue) { c.0 },
      initial: empty,
      project: fn(b, _) { #(b, Nil) },
      save: fn(_, _, next, _) { next },
    ),
    issue_rule(),
  ))
```

`define` there is the example's own helper around `workflow.define`.

A document read covers the whole aggregate. Two unrelated changes to one
customer conflict, and one corrupt document blocks every workflow that reads
that customer. Prefer named columns where independent updates or selective
repair matter.

## Limits worth testing in a real application

- Columns are non-null `text`, `bigint`, `boolean` or enum text. Keys are
  text. There are no nullable, numeric or time columns, no grandchild tables
  and no adoption of existing tables. An installed table's shape cannot
  change; declare a new table.
- Reads are points, whole groups and counts. A group's whole history is read
  to compute a total ([PROPOSALS.md](PROPOSALS.md) P2).
- Projection and save functions are application code. The compiler checks
  their types and Folio checks that writes come from cells of the current
  attempt. Neither proves that a projection includes every relevant fact,
  that save preserves unrelated data, or that two mappings are equivalent.
- Align domain limits across representations. A document's integer can
  exceed `bigint`, an aggregate codec may accept a NUL character that a
  column refuses, and list order can differ. Choose canonical orderings and
  check bounds in shared rules.
- Use the memory store for constraint, trace and schedule tests, and
  PostgreSQL for real races and failures.
