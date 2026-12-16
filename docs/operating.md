# Operating canton

How to run a system in production: copies, what to watch, what a person
does with parked work, and how to upgrade. The rules behind each answer
are in [design.md](design.md).

## Running copies

- Run a `canton/driver` under your supervisor in every copy of the
  service: `driver.supervised(system, driver.defaults(), driver.real_time())`.
  A copy without a driver only sends commands; nothing it writes moves on
  until some copy's driver takes it.
- Any number of copies may run on one store. `pending` claims what it
  offers to a copy for `Options.claim` (30 seconds by default); the other
  copies take other work. Throughput rises with copies while the store has
  room; on one store, short turns did not go faster with four copies than
  with two in the benchmarks, as copies still queue on a reader's places
  when they note and claim new work.
- A copy that dies, or lives and cannot finish its work (its store
  connections broken, say), holds back the work it claimed for at most
  one claim: a claim is never extended. Nobody has to do anything: the
  next copy to look takes it over.
- Calling `pending` takes work. A health check, a status page or an audit
  that wants to know whether work is waiting reads `system.watch`. A
  shorter claim hands work over sooner, and must stay longer than the
  slowest piece of work, an outside call included, or two copies perform
  it at once. That is safe (it applies once) but wasted.
- A copy should list no more work (`pending(at_most:)`) than it can
  perform within one claim: work it lists and has not performed when the
  claim lapses goes to the other copies, and comes back to it only a claim
  later.
- A driver looks for work at least every `longest_sleep` (1 second by
  default), because work written by another copy does not wake it.
  `driver.nudge` brings a look forward. To run a copy's own new work at
  once, make a `process.Name` first, give it to the driver's options
  (`name`), and pass the system
  `on_commit: Some(fn(_, _) { driver.nudge(process.named_subject(name)) })`.
- On Postgres, keep each pool's checkout limit above the lock budget, and
  do not set `transaction_timeout` or `idle_in_transaction_session_timeout`
  on its connections. The pool library keeps a connection the server
  closed; the backend tries an operation that met one again on another
  connection, but each connection the server closes stays dead in its
  pool. After the database restarted, or dropped connections, restart
  the copies (or their pools) when convenient.

## What to watch

`system.watch` reads these from indexes, never by scanning the store:

| Field      | Says                                                                | Watch for                                       |
| ---------- | ------------------------------------------------------------------- | ----------------------------------------------- |
| `lag`      | per reader and source: lines behind, and how long the oldest waited | an age that grows: the copies cannot keep up    |
| `retrying` | work being tried again after a pause                                | a count that stays up: a receiver or store down |
| `parked`   | work parked for a person                                            | anything above zero                             |

`driver.status` says, per copy, how many rounds it took, what it performed
and settled, how many rounds failed, the last error and the backoff: watch
for a last error that does not clear.

## Parked work

Parked work waits for a person, and holds back only the later lines of its
own partition, for its own reader.

1. List it: `system.parked(system)`, or `system.parked_in(context)` for a
   context's refusals in its own type. Each says why it parked and since
   when.
2. Fix the cause: the receiver's code, its data, or what it waits for.
3. Either `system.retry(system, work)` to try it again, or
   `system.skip(system, work, by:, because:)` to pass it over. A skip is
   recorded with who and why; a skipped ask answers its asker, and a
   skipped call its caller, that it was passed over.

A call's result is stored before the calling context hears it, so
retrying a refused result never calls the outside again. A call is
performed again only when what performs it crashes or its result could
not be stored: always under the same id, which the outside must take as
the same call.

## Upgrading

- The inbox has one version at a time. To change a command's shape, drain
  first: stop sending the old commands, let the drivers settle, check that
  `system.lag` is zero and nothing is parked for that inbox, then deploy
  the new version.
- The library's tables carry a version. A start refuses tables at another
  version; apply the migrations of the new release (`postgres.migrations`)
  with your migration tool before the new copies start.
- Retention: nothing is deleted. Lines, records and tracks stay in the
  store; the reads above do not grow with them, but disk does.
