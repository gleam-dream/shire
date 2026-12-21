# Ledger consumer: friction report

A receivables ledger built only against Folio's public API. It is one context
rooted on the account ID, with three tables of its own (`accounts`,
`invoices`, `payments`) and five workflows (`credit`, `invoice`, `payment`,
`collection`, `reopen`) that write overlapping rows.

| File | Holds |
| --- | --- |
| `src/ledger/policy.gleam` | the domain types and the credit limit rule, `admit`; no Folio types |
| `src/ledger.gleam` | the five workflows, written once for both backends |
| `src/ledger/postgres.gleam`, `src/ledger/sql/` | the PostgreSQL ports and their queries |
| `src/ledger/memory.gleam` | the memory ports, over a book per account |
| `priv/migrations/` | Folio's tables, then the ledger's |

Run `./run.sh` (toolchain on PATH). It runs `src/ledger_memory.gleam`,
`src/ledger_probes.gleam` (one reproduction for each finding marked *probe*)
and `src/ledger_postgres.gleam` against a disposable cluster.

## The credit limit

The rule is that an account's open total never exceeds its limit. It spans all
invoices of an account, so no `CHECK` can state it, and Folio does not enforce
it. It holds because the three workflows that can break it load the account's
`Standing` (the account and its open total) inside their own turn and decide
from it: `credit` when it lowers the limit, `invoice` when it issues, and
`reopen`.

What `src/ledger_postgres.gleam` shows, on different invoices of one account:

- 48 processes issue 100 against a limit of 1000. Exactly 10 commit, and the
  other 38 get `OverLimit`.
- Four reopens race eight issues for 200 of headroom. Exactly two commit, and
  the total ends at the limit.
- A reopen is overtaken between its load and its save by another turn that
  commits: an issue, a limit cut, or a reopen of another invoice. Each fits
  alone. The reopen's first load sees a total of 100. PostgreSQL refuses that
  attempt, Folio loads again, and the reopen is refused with `OverLimit`.
- **Control.** The same schedules run over a `reopen` port that reports an open
  total of 0 instead of reading it. Every one of them ends over the limit. In
  memory, one of 300 explored seeds finds the breach too.
- **Control, outside the turn.** The overtaken reopen runs over a port that
  reads the total on another connection. It ends over the limit each time. This
  needs thousands of receipts and invoices between the keys of the two turns:
  without them they share index pages, and PostgreSQL refuses the reopen for
  that. The race of four reopens and eight issues does not catch this port.

`src/ledger/sql/over_limit.sql` is the audit query. It lists every account that
owes more than its limit. It takes no parameter, so an operator can schedule
the file with `psql -f`. It finds nothing before the controls run, and then
exactly their seven accounts.

## What held

- **Duplicates.** The same ID and payload returns the first outcome, also after
  the facts changed. Another payload or destination gives `ReusedId`. 12 racing
  identical submissions share one outcome. 8 racing payloads under one ID give
  1 acceptance and 7 `ReusedId`. One payment ID raced on two invoices commits
  one row and one `DuplicatePayment`, with no duplicate-key fault.
- **Memory and PostgreSQL agree.** One scenario runs on both through
  `runtime.checked`. The audits, with the state and facts each turn loaded,
  match apart from the time, and so does the account's whole book.
- **Conflicts were real.** The server log shows 38 to 46 serialization failures
  a run, and no deadlock. No call answered `Busy` in the race of 48.
- **Money is exact.** Amounts are `bigint` columns and Gleam integers. A total
  of 2^53 + 2 is read back exactly. A limit of 2^63 is refused by `port.bigint`
  and the turn records nothing.

## What written ports made better

- **The open total reads only open invoices** (finding 6). The query is a `sum`
  with a `WHERE`, and a partial index answers it. An account with 5000 paid
  invoices still issues. A bounded read of the whole group used to end in a
  fault for every later turn.
- **A payment references its invoice** (finding 11) by a foreign key. Table
  mappings could not declare a child of a child.
- **The schema states more rules**: the amount paid is within the amount, an
  invoice is `paid` exactly when nothing is owed, and a cancelled one has no
  payment.
- **`checked` works.** With `Overdue` deliberately saved as `reminded`, the
  scenario stopped with `Port("the state loaded after the save is not the
  evolved state")`.
- **`Step.before`** lets the payment port leave the account row alone when its
  credit did not change.
- **Enum columns** need no error case: Squirrel makes a Gleam type of each, and
  the compiler checks both directions of the mapping.

## Open findings

Numbers up to 12 are those of the first report.

### 1. Unsafe: nothing makes a new workflow load the total

A new workflow that raises the open total and does not load it compiles and
commits. The control shows it. The port's type helps a little: `reopen`'s facts
are a `Standing`, so its port has to supply a total, but any integer will do.
What is left is one shared function (`standing` in `postgres.gleam`), review,
the audit query, and a concurrent test for each such workflow.

### 3. Unsafe: a deadline slot belongs to one workflow instance (*probe*)

The due deadline is armed by the `invoice` instance. `workflow.disarm("due")`
from another workflow of the same account is accepted and does nothing.

- Cancelling had to share the `invoice` address with issuing in order to disarm
  the deadline, which causes finding 4.
- A paid invoice's deadline still fires, and `collection` refuses it with
  `Settled`.
- `reopen` arms the next collection step in a slot of its own, because it
  cannot renew the slot of `invoice`. A later cancellation cannot disarm it,
  and an invoice cancelled after its reminder keeps `collection`'s deadline
  too. A deadline of a cancelled invoice is refused with `Settled`. If the
  invoice is reopened first, two deadlines are due for one step: one takes it
  and the other gets `OutOfStep`. The scenario shows each case on both stores.

Proposal: name the owner of the slot, `workflow.disarm_at(address, command,
slot)`, or refuse to disarm a slot that the instance never armed.

### 4. Unsafe: one facts type for all commands of an address

`Issue` needs the standing and `Cancel` does not, so the fact is
`Option(Standing)`. `decide_invoice` then has a case that cannot happen:

```gleam
Issue(..), None, None -> panic as "issue without standing"
```

Loading the standing for `Cancel` too would avoid the case, and would make
cancellations conflict with every issue on the account.

### 7. Repetitive: `react` does not see the command

`Issued`, `Escalation` and `Reopened` carry the account and invoice IDs only
for `react`. `save` does not need them, because its `Step` has the command. When
`reopen` began to arm a deadline, its change had to grow from an `Invoice` to
the record `Reopened`, and with it the type of the port on both backends.

Every `evolve` here only wraps the change in `Some`. The ports save from
`change`, not from `after`: the state is an `Option`, and `after` would add a
`None` case that no decision makes.

### 9. Unsafe: deadline targets are public addresses

Any caller can submit a `Collect` before it is due, so `decide_collection`
compares the time with the due time again. The scenario's `early` submission
shows it. Proposal: an address that `runtime.submit` refuses and only a
delivery reaches.

### 12. Minor: a consumer cannot see attempts

A turn that was retried looks like any other. The checks count the serialization
failures in the server log, and the overtaken reopen reports each load by a
message from inside the port.

### 13. A port cannot be wrapped in a test

To hold a turn between `load` and `save`, or to replace a `load`, a test needs
the port's two functions. A `Port` does not give them back. The application
therefore exports `postgres.reopen(load)` and `postgres.load_reopen`, which only
the checks use:

```gleam
postgres.reopen(fn(db, c) {
  use loaded <- result.map(postgres.load_reopen(db, c))
  rival()
  loaded
})
```

STORAGE.md asks for one such test per shared rule, so every consumer needs this.
Proposal: `port.loaded(port, fn(command, state, facts) -> Nil)`, called after
each load.

### 14. Repetitive: one record is described many times

An invoice is now a Gleam type, a table, two Squirrel row types (`InvoiceRow`
and `InvoicesRow`), a decoder for each, the arguments of `put_invoice`, and a
codec. The codec exists only because `port.recorded` needs one for the state
and the facts: about 45 lines for the replay of five workflows. Column mappings
described it once.

### 15. Unsafe: the arguments of a generated insert have no names

Squirrel calls them `arg_1` to `arg_7`, and three in a row are integers.
Exchanging the amount and the applied part of a payment compiled. `checked` did
not see it, because `load` reads only whether the payment exists. A `CHECK` on
the table stopped it. This is Squirrel's behaviour, not Folio's, but every
`save` meets it.

### 16. Unsafe: `port.bigint` is easy to forget

The ledger calls it for seven parameters. Leaving one out compiles, and the
driver then stores a wrapped number.

### 17. The open total is defined twice

`policy.open_total` serves the memory port and `standing.sql` serves
PostgreSQL. The audit query repeats it a third time. The scenario, run on both
stores, is what keeps them equal.

### 18. An inline port needs annotations

The compiler does not carry the types of the `Ports` record into a port written
in place. `s.change.value` did not compile until `save` was written as
`fn(db, s: Step(InvoiceCommand, Option(Invoice), InvoiceChange))`.

## Fixed findings

| Finding | Now |
| --- | --- |
| 2. Child tables needed an internal function | the application writes its own tables |
| 5. Codecs repeated each variant | `codec.variants` declares it once. A codec that loses information is still found only when a value is written (*probe*) |
| 6. The open total read the whole history | see above |
| 8. A delivery hid its outcome | `runtime.deliver` returns it, and `runtime.audit_delivery` finds it (*probe*) |
| 10. An address without a workflow built | `context.build` answers `Undefined` (*probe*). An address of another definition is still found only in the turn |
| 11. Payments could not reference invoices | see above |

## Rules that are the application's

- The credit limit (finding 1).
- A payment references an existing invoice of its account: `decide_payment`
  refuses it first, and the foreign key is behind it.
- Collection stops when an invoice is settled: by a refusal when the deadline
  fires (finding 3).
- A collection step happens only after its due time (finding 9).
- A deadline that outlives a cancellation is refused with `Settled`
  (finding 3).
