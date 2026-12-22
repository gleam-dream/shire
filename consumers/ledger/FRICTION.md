# Ledger consumer: friction report

A receivables ledger built only against Folio's public API. It is one context
rooted on the account ID, with three tables of its own (`accounts`,
`invoices`, `payments`) and six workflows (`credit`, `invoice`, `payment`,
`collection`, `reopen`, `closing`) that write overlapping rows.

| File | Holds |
| --- | --- |
| `src/ledger/policy.gleam` | the domain types and the credit limit rule, `admit`; no Folio types |
| `src/ledger.gleam` | the six workflows, written once for both backends |
| `src/ledger/postgres.gleam`, `src/ledger/sql/` | the PostgreSQL ports and their queries |
| `src/ledger/memory.gleam` | the memory ports, over a book per account |
| `priv/migrations/` | Folio's tables, then the ledger's |

Run `./run.sh` (toolchain on PATH). It runs `src/ledger_memory.gleam`,
`src/ledger_probes.gleam` (one reproduction for each finding marked *probe*)
`src/ledger_postgres.gleam` and `src/ledger_erasure.gleam` against a
disposable cluster.

## Erasing a person

The account ID is the person's address, so it is in keys, commands, message IDs
and bank references. `src/ledger_erasure.gleam` erases one of two accounts:
`closing` deletes its rows, and `runtime.erase` with `ledger.about(account)`
what Folio keeps. `about` decodes the command of each workflow with its codec;
a workflow that is not listed is reported as `unread`.

- Before, six tables name the person. After the first pass only `folio_pending`
  does, with the two deadlines not delivered yet, which the erasure lists.
  They are delivered, refused, and gone with the second pass.
- `public.named` (`scripts/named.sql`) then finds the person in no table. A
  repeated message, a second delivery and an audit answer `Erased`, and the
  other account's turn still replays.
- **A backup brings the person back.** The database is restored from a real dump
  taken before the erasure, and the same steps erase the person again.
- **Control.** After `runtime.forget` the old request runs again.
- **Friction.** Deadlines keep an account from being erased at once: `closing`
  cannot disarm a slot of another instance (P4 in the
  [proposals](../../PROPOSALS.md)), so one waits until they are due.

## The credit limit

The rule is that an account's open total never exceeds its limit. It spans all
invoices of an account, and Folio does not enforce it. Two things do:

- **The workflows.** The three that can break it load the account's `Standing`
  (the account and its open total) inside their own turn and decide from it:
  `credit` when it lowers the limit, `invoice` when it issues, and `reopen`.
  They give the refusal and its numbers.
- **The database.** The migration `beside_ledger_limit` adds what each account
  owes, `open_cents`, kept by a trigger on `invoices`, and the constraint
  `accounts_within_limit`. It holds for every writer. `reopen` names the
  constraint in its decision, so there it is an `OverLimit`; anywhere else it is
  the fault `Constraint("accounts_within_limit")`.

`run.sh` makes two databases, one of them without that migration. What
`src/ledger_postgres.gleam` shows in both, on different invoices of one account:

- 48 processes issue 100 against a limit of 1000. Exactly 10 commit, and the
  other 38 get `OverLimit`.
- Four reopens race eight issues for 200 of headroom. Exactly two commit, and
  the total ends at the limit.
- A reopen is overtaken between its load and its save by another turn that
  commits: an issue, a limit cut, or a reopen of another invoice. Each fits
  alone. The reopen's first load sees a total of 100. PostgreSQL refuses that
  attempt, Folio loads again, and the reopen is refused with `OverLimit`.

Without the migration:

- **Control.** The same schedules run over a `reopen` port that reports an open
  total of 0 instead of reading it. Every one of them ends over the limit. In
  memory, 20 of 300 explored seeds find the breach too.
- **Control, outside the turn.** The overtaken reopen runs over a port that
  reads the total on another connection. It ends over the limit each time. This
  needs thousands of receipts and invoices between the keys of the two turns:
  without them they share index pages, and PostgreSQL refuses the reopen for
  that. The race of four reopens and eight issues does not catch this port.

With it:

- The first control is refused: alone at the limit, in the race, where exactly
  two of twelve commit, and overtaken by each of the three. Its refusal says
  `OverLimit(0, 1000)`, because it read no total. A memory port with the same
  mistake and the same constraint leaves an equal receipt.
- The second control runs again, because the row of the account changed since
  its snapshot, and then sees the total and refuses.
- An `invoice` port that forgets the total, whose decision names no constraint,
  ends with the fault. The limit holds and nothing is recorded.
- Plain SQL is stopped too: an insert, an update of the amount, an invoice moved
  to another account, a lower limit, and ten inserts at once for two places.
- At the end every account's total equals the sum of its open invoices.
- The migration refuses a database with an account over its limit, and counts
  what the other accounts owe.

`src/ledger/sql/over_limit.sql` is the audit query. It lists every account that
owes more than its limit. It takes no parameter, so an operator can schedule
the file with `psql -f`. Without the migration it finds nothing before the
controls run, and then exactly their seven accounts. With it, it finds nothing.

## What held

- **Duplicates.** The same ID and payload returns the first outcome, also after
  the facts changed. Another payload or destination gives `ReusedId`. 12 racing
  identical submissions share one outcome. 8 racing payloads under one ID give
  1 acceptance and 7 `ReusedId`. One payment ID raced on two invoices commits
  one row and one `DuplicatePayment`, with no duplicate-key fault.
- **Memory and PostgreSQL agree.** `folio/conformance` sends 67 commands and
  deliveries to both, on checked stores. The receipts, with the state and facts
  each turn loaded, the accounts' whole books and the deadlines are equal after
  each. No step is an exception.
- **A number past its column is refused, on both stores alike.** `save` cannot
  refuse, so the rules compare with `policy.most`: limits, amounts, due times,
  and the credit that a payment would leave. The open total needs no bound of
  its own, because it stays within the limit. The scenario takes each of them
  to the largest number and one past it. The caller gets `InvalidLimit` or
  `InvalidAmount`, which is recorded. A due time gets `InvalidAmount` too: a
  refusal of its own would be another stored format, and so a new release.
- **Conflicts were real.** The server log shows 45 serialization failures in the
  database without the trigger and 50 in the one with it, in each of three runs,
  and no deadlock. The two do not run the same checks. No call answered `Busy`
  in the race of 48.
- **Money is exact.** Amounts are `bigint` columns and Gleam integers. A total
  of 2^53 + 2 is read back exactly. A limit of 2^63 is refused by the rule, and
  the refusal is recorded.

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
  credit did not change. The trigger behind the credit limit writes that row
  all the same, since a payment changes what the account owes. So payments on
  different invoices of one account now wait for each other. That is the price
  of the constraint, and a reason to keep a total this way only for a rule that
  is worth it.
- **Enum columns** need no error case: Squirrel makes a Gleam type of each, and
  the compiler checks both directions of the mapping.

## Open findings

Numbers up to 12 are those of the first report.

### 1. Nothing makes a new workflow load the total

A new workflow that raises the open total and does not load it compiles. It can
no longer pass the limit: the constraint stops it, as shown above. What is left
is a worse answer. The caller gets a fault, or a refusal whose total is wrong,
until the port loads the `Standing` and the decision uses `admit`. A rule that
no trigger keeps has the old problem in full.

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

### 7. Repetitive: every `evolve` only wraps the change in `Some`

The change of the three invoice workflows is the next invoice. The ports save
from `change`, not from `after`: the state is an `Option`, and `after` would add
a `None` case that no decision makes.

### 9. Unsafe: deadline targets are public addresses

Any caller can submit a `Collect` before it is due, so `decide_collection`
compares the time with the due time again. The scenario's `early` submission
shows it. Proposal: an address that `runtime.submit` refuses and only a
delivery reaches.

### 12. Minor: a consumer cannot see attempts

A turn that was retried looks like any other. The checks count the serialization
failures in the server log, and the overtaken reopen reports each load by a
message from inside the port.

### 14. Repetitive: one record is described many times

An invoice is now a Gleam type, a table, two Squirrel row types (`InvoiceRow`
and `InvoicesRow`), a decoder for each, the arguments of `put_invoice`, and a
codec. The codec exists only because `port.recorded` needs one for the state
and the facts: about 45 lines for the replay of six workflows. A mapping
could describe it once, and Folio leaves that to the application.

### 15. Unsafe: the arguments of a generated insert have no names

Squirrel calls them `arg_1` to `arg_7`, and three in a row are integers.
Exchanging the amount and the applied part of a payment compiled. `checked` did
not see it, because `load` reads only whether the payment exists. A `CHECK` on
the table stopped it. This is Squirrel's behaviour, not Folio's, but every
`save` meets it. The comparison with the memory port now shows both sides, at
the payment that is the first with two different amounts.

### 17. The open total is defined in four places

`policy.open_total` serves the memory
port, `standing.sql` serves PostgreSQL, the audit query repeats it, and the
trigger has `ledger.owed`. The scenario, run on both stores, keeps the first two
equal, and a query at the end of the checks compares the trigger's total with a
sum. `standing.sql` could read `open_cents`. It does not, so that the ports alone
keep the limit in the database without the trigger.

### 18. An inline port needs annotations

The compiler does not carry the types of the `Ports` record into a port written
in place. `s.change.amount` did not compile until `save` was written as
`fn(db, s: Step(InvoiceCommand, Option(Invoice), Invoice))`.

## Fixed findings

| Finding | Now |
| --- | --- |
| 2. Child tables needed an internal function | the application writes its own tables |
| 5. Codecs repeated each variant | `codec.variants` declares it once. A codec that loses information is still found only when a value is written (*probe*) |
| 6. The open total read the whole history | see above |
| 7. `react` did not see the command, so three changes repeated its IDs | `react` is given the step that `save` is given, and those changes are the next `Invoice` |
| 8. A delivery hid its outcome | `runtime.deliver` returns it, and `runtime.audit_delivery` finds it (*probe*) |
| 10. An address without a workflow built | `context.build` answers `Undefined` (*probe*). An address of another definition is still found only in the turn |
| 11. Payments could not reference invoices | see above |
| 13. A port could not be wrapped in a test | a test builds its own port from functions that the application exports, as STORAGE.md says: `postgres.reopen(load)` and `postgres.load_reopen` |
| 16. `port.bigint` was easy to forget | the driver refuses an integer that does not fit its column. That ends the turn with a fault, so the rules refuse such a number first |

## Rules that are the application's

- The credit limit (finding 1), in its rules and in its tables.
- A payment references an existing invoice of its account: `decide_payment`
  refuses it first, and the foreign key is behind it.
- Collection stops when an invoice is settled: by a refusal when the deadline
  fires (finding 3).
- A collection step happens only after its due time (finding 9).
- A deadline that outlives a cancellation is refused with `Settled`
  (finding 3).
