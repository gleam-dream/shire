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
- The count of attempts in worker events.
- A `SchemaChanged` that names what differs.

## P7. Protocols between two contexts

- Outlets cannot be connected in memory, and `simulation` schedules one store.
  So a protocol between two contexts has no repeatable test. A link in memory
  and a schedule over several stores (send, lose an answer, reorder) would give
  one.
- A refusal cannot publish effects, and there is no way to reply. A receiver
  therefore submits twice, in two transactions, under a reply ID it builds by
  hand. An outlet whose typed answer is submitted back in the transaction that
  consumes the request would remove that.

## Left out on purpose

Each gap has a sign that would bring the work back.

| Gap today | Sign to act on | Then |
| --- | --- | --- |
| A wrong `save` is silent in production | One mismatch found outside a test | Check a sample of turns in production |
| A writer forgets a shared rule | An audit query finds a breach | A check on the context, after `save` |
| A port's writes survive when it ends the transaction itself | One case outside a test | Give ports a connection that cannot open a transaction |
| An integer reaches a query without `port.bigint` | One wrapped value | Generate the check with the queries |
| Nothing detects a changed rule without a new revision, or a wrong reason in a file beside running code | An old writer in production | Decide recorded turns again with the new code, and run the old code on the new tables |
| Service pauses at each new revision | A consumer that cannot accept it | Let a definition serve two revisions |
| A caller can wait 25 s for `Busy` | A caller's own limit passes first | A limit for the whole call |
| Cigogne gives 5 s to a whole batch | A migration that cannot be split | Ask Cigogne for a setting |
| A server's clock can step back, and Folio does not compare a turn's time with the instance's previous one | A rule broken by time running backwards | Keep the last time on the instance and refuse an earlier one |
