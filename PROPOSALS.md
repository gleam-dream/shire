# Open proposals

For the library's owner and contributors. These changes would alter the public
API or the turn, and none is built. Each needs a prototype, the same behaviour
on both stores, and a consumer rewritten with it before it lands. The evidence
comes from the two consumers' reports,
[ledger](consumers/ledger/FRICTION.md) and
[reservations](consumers/reservations/FRICTION.md), which use these numbers.

For the API available today, see the [module index](SURFACE.md#module-index).
For release criteria and operational work, see [release readiness](RELEASE.md).

## P4. Cancel a deadline of another instance

A deadline belongs to the instance that armed it, and another workflow cannot
disarm it. Proposal: `workflow.disarm_at(deadline, command)`, with the owner
computed from the key of the deadline's own workflow.

## P5. Smaller points

- Addresses for deliveries only, which `submit` refuses.
- An effect's target from another definition refused by `context.build`, not by
  every turn that produces it.
- One facts type for each command of an address, instead of one type with an
  `Unread` case.
- How often an item had failed before, in the event of its delivery.
- A `SchemaChanged` that names what differs.

## Left out on purpose

Each gap has a sign that would bring the work back.

| Gap today | Sign to act on | Then |
| --- | --- | --- |
| A wrong `save` is silent in production | One mismatch found outside a test | Check a sample of turns in production |
| A writer can forget a shared rule that the application's tables do not keep | An audit query finds a breach of a rule that no [trigger and constraint](STORAGE.md#a-rule-that-every-writer-must-keep) can state | A check on the context, after `save` |
| A changed rule is found only for a recorded port, and a changed `load`, or a false reason under which old code still runs, not at all | An old writer in production that the rehearsal let through | Run the new `load` beside the old one on the same rows |
| Service pauses at each new revision | A consumer that cannot accept it | Let a definition serve two revisions |
| Cigogne gives 5 s to a whole batch | A migration that cannot be split | Ask Cigogne for a setting |
| Shire does not notice that a database was copied | One copy that sent its original's messages | Keep where the database runs, and refuse to send from another place until somebody says why it moved |
| The reply to a request and the end of the request are two transactions | A consumer whose load the extra commit limits | Commit both in one, where the contexts share a database |
| An erasure reads every receipt | A journal whose pass takes longer than an operator can wait, or erasures every hour | Let `about` name instances, and find their receipts by an index |
| No call discards an item that nobody will repair | Operators who delete rows of `shire_pending` by hand every week | A call that deletes a paused item and leaves a receipt |
| A worker's look for replies reads past the other context's due backlog | Looks that take longer than the poll, beside a backlog of many hundred thousand | An index of the replies alone |
| An instance has one deadline of each declared name, so it cannot have a number of them that only its data knows | An instance whose parts each need a deadline and cannot be instances of their own | A declared family of deadlines, armed with a part in a codec of its own |
| Only the messages of one turn can keep an order | A consumer that reads another context's changes one after another | Streams with a number, which their receiver checks |
| A circle through a receiver written by hand is not found | One that ran without an end | Hand the receiver how many turns led to a message, and let `submit` take it |
| A poll looks up each due message that waits for another | A queue where tens of thousands wait behind paused ones | Keep on the row that it waits |
| A server's clock can step back, and Shire does not compare a turn's time with the instance's previous one | A rule broken by time running backwards | Keep the last time on the instance and refuse an earlier one |
