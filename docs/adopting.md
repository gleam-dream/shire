# Putting a state machine beside existing code

How code outside a state machine, an application with tables of its own,
hands a state machine a command so that its own write and the command
cannot come apart.

## The cause

They come apart when one fact has two writers: a table that ordinary code
writes, and a command to a state machine that records the same thing.
Repairing the gap between them is not the cure; removing the second writer
is.

## The state machine writes first

The outside event is the command. A person's approval on an existing
screen is sent as it happens, under the id the screen already gives it,
and the state machine records it in its turn: its state, the facts it
announces and the record of the id commit together, or nothing does. The
screen's id makes sending again safe: a send whose answer was lost, or
that crashed before its commit, is sent again under the same id, and the
state machine applies it once and answers as the first time. This needs
nothing beyond `system.send`.

From `test/adopting_example.gleam`, which runs on the memory backend:

```gleam
  |> shire.accepts(inbox, decide: fn(_approvers, _at, approve: Approve) {
    Accept([approve.by], [shire.announce(approved(), approve)])
  })
```

```gleam
  // The screen's own id for the approval is the command's id.
  let approve = fn() {
    system.send(
      approvals,
      contract.id("screen-approval-17"),
      "ana",
      Approve(run: "r1", by: "ana"),
    )
  }
  let first = approve()
  // The screen never heard the answer, and sends again: applied once.
  let again = approve()
```

## A table existing code reads

Existing code keeps reading its table; it stops writing it. The table is
written from what the state machine stores or announces, in one of two
ways.

**In the same transaction as the turn.** A storage of the author's writes
the table with the turn's own connection (`shire_postgres.connection`):
the row commits with the turn, or not at all, whether the turn is refused,
crashes after the row, or its commit fails. From the Postgres package's
`test/postgres/adopting_storage.gleam`:

```gleam
pub fn with_rows(
  inner: Storage(state, command, change),
  row: fn(Partition, change) -> pog.Query(Nil),
) -> Storage(state, command, change) {
  Storage(..inner, runs_on: postgres.kind, save: fn(turn, changed) {
    use Nil <- result.try(inner.save(turn, changed))
    write_rows(turn, changed.changes, row)
  })
}
```

The table must live in the database of the state machine's own pool, in
its schema or another the state machine's role may write. Each statement
is one more round trip, run under the partition's lock, which is held to
the commit: a slow write keeps the partition's other turns waiting. Never
open a transaction on that connection, and return a statement's error as
`SaveFailed` rather than swallow it. The memory backend has no table of the
application's; there the state machine's own state, read with
`system.read`, stands in for it.

**By a listener.** A state machine that hears the fact writes the table in
its own turn, `storage.writes` with `shire.keeps_nothing`, through its own
store, whose turn commits in its own database
([postgres/docs/design.md](../postgres/docs/design.md)). The table lags the
fact and never disagrees with it: the listener's turn is recorded under
an id derived from the fact's line, so a delivery tried again, or taken by
two copies, writes once.

Write in the same transaction when existing code must read its own write
at once; use a listener when the table may lag, lives in another database,
or is written by several state machines.

## When an existing table must stay the origin

Sometimes the screen's table cannot move into a state machine yet. Then
the application keeps the second writer, on three rules:

1. Record what is still to send in the same transaction as its own write.
2. Send under an id derived from the origin's id, never a fresh one.
3. Send until answered, applied or refused; on anything else, keep it and
   send again later.

From the Postgres package's `test/postgres/adopting_fallback.gleam`:

```gleam
pub fn approve(
  app: App,
  id: String,
  run: String,
  by: String,
) -> Result(Nil, pog.TransactionError(pog.QueryError)) {
  use tx <- pog.transaction(app.pool)
  use _ <- result.try(insert(app, tx, "approvals", ToSend(id:, run:, by:)))
  insert(app, tx, "to_send", ToSend(id:, run:, by:))
}

/// Send each command still to send, under its approval's id, and mark it
/// sent once answered; anything else is sent again on the next pass.
pub fn send_pending(app: App, approvals: Approvals) -> Nil {
  list.each(still_to_send(app), fn(to_send) {
    case send(approvals, to_send) {
      True -> mark_sent(app, to_send.id)
      False -> Nil
    }
  })
}
```

A crash after the application's commit leaves the command to send; a crash
after the send and before the mark sends it again, which the id makes
safe; a store that does not answer leaves it to the next pass. This lives
in the application, not in the library.

## Why the library has no entry for the caller's transaction

An entry that wrote a command inside the caller's own transaction would
make the second writer permanent instead of removing it, and would tie the
library to the caller's database and its transactions. It comes back if
several boundaries repeat the fallback above with no prospect of moving
their origin into a state machine.

## Reads

Existing code reads what the state machine wrote, through `system.read`,
the facts it announced (`system.facts`), or a table kept as above. It
never writes it.
