# Open proposals

For the library's owner and contributors. These changes would alter the public
API or the turn, and none is built. Each needs a prototype, the same behaviour
on both stores, and a consumer rewritten with it before it lands. The evidence
comes from the two consumers' reports,
[ledger](consumers/ledger/FRICTION.md) and
[reservations](consumers/reservations/FRICTION.md), which use these numbers.

## P4. Cancel a deadline of another instance

A slot belongs to the instance that armed it, and `disarm` from another workflow
silently does nothing. Proposal: `workflow.disarm_at(address, command, slot)`,
with the owner computed from the target's key.

## P5. Smaller points

- Addresses for deliveries only, which `submit` refuses.
- An effect's target from another definition refused by `context.build`, not by
  every turn that produces it.
- One facts type for each command of an address, instead of one type with an
  `Unread` case.
- How often an item had failed before, in the event of its delivery.
- A `SchemaChanged` that names what differs.

## P7. Protocols between two contexts

- A message ID holds the name of the sending context and not its deployment, so
  two deployments that send to one receiver
  [collide there](STORAGE.md#two-deployments-one-receiver). An identity of the
  deployment in the ID would end that. `test/link_check.gleam` holds today's
  behaviour.
- A `link.request` whose receiver answers `Owe` is rejected as `owed`, because
  the answer comes later and nothing brings it back. A settlement that replies
  would.
- `link.request` replies in one transaction and consumes the request in another.
  One transaction for both would save a commit for each request.

## Left out on purpose

Each gap has a sign that would bring the work back.

| Gap today | Sign to act on | Then |
| --- | --- | --- |
| A wrong `save` is silent in production | One mismatch found outside a test | Check a sample of turns in production |
| A writer can forget a shared rule that the application's tables do not keep | An audit query finds a breach of a rule that no [trigger and constraint](STORAGE.md#a-rule-that-every-writer-must-keep) can state | A check on the context, after `save` |
| A changed rule is found only for a recorded port, and a changed `load`, or a false reason under which old code still runs, not at all | An old writer in production that the rehearsal let through | Run the new `load` beside the old one on the same rows |
| Service pauses at each new revision | A consumer that cannot accept it | Let a definition serve two revisions |
| Cigogne gives 5 s to a whole batch | A migration that cannot be split | Ask Cigogne for a setting |
| A server's clock can step back, and Folio does not compare a turn's time with the instance's previous one | A rule broken by time running backwards | Keep the last time on the instance and refuse an earlier one |
