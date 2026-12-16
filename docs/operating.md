# Operating canton

How to run a system in production: copies, what to watch, what a person
does with parked work, how to upgrade, and what is kept. The rules behind each answer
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
  next copy to look takes it over. A copy that stops its driver
  (`driver.stop`) holds back nothing: the driver lets go of what it took
  and did not do (`system.release`), and the next copy to look takes it at
  once. A call it began stays held for the call's patience.
- Calling `pending` takes work. A health check, a status page or an audit
  that wants to know whether work is waiting reads `system.watch`. A
  shorter claim hands work over sooner, and should stay longer than the
  slowest turn, or two copies run it at once. That is safe (it applies
  once) but wasted. An outside call is not bound by the claim: it is held
  for its own patience (below).
- A copy should list no more work (`pending(at_most:)`) than it can
  perform within one claim: work it lists and has not performed when the
  claim lapses goes to the other copies, and comes back to it only a claim
  later.
- A driver looks for work at least every `longest_sleep` (1 second by
  default), because work written by another copy does not wake it.
  `driver.nudge` brings a look forward. To run a copy's own new work at
  once, make a `process.Name` first, give it to the driver's options
  (`name`), and call `driver.nudge(process.named_subject(name))` after
  sending. A nudge to a driver that does not run (not started yet,
  stopped, or restarting under its supervisor) is dropped, never a crash
  of the sender; `driver.status` is then an error and `driver.stop` does
  nothing.
- Telemetry is one function given in the system's options (`observe`):
  each direct command's turn (`Sent`) and each piece of work performed
  (`Performed`), with how long it took by the backend's clock and what
  came of it. A crash in it is dropped, and it must return at once.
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
and settled, how many outside answers it dropped, how many rounds failed,
the last error and the backoff: watch for a last error that does not
clear, and for dropped answers (below).

## Outside calls

An outside call is performed at most once: the library never calls an
outside twice under one call id, and never calls again by itself. A copy
marks the call begun, in the store, before it calls; a copy that finds
it begun does not call.

- **Uncertain results.** A call's result is uncertain (`Refused(Uncertain
(reason))`) when the outside said so, when what performs it crashed
  (the reason says `what performs the call crashed: …`), or when its
  patience lapsed with no result stored (`the call's patience lapsed with
no result stored`). The last one also follows a copy that died, or lost
  its store, while it called, and a copy that died between marking a call
  and calling it: then nothing was sent though the result is uncertain.
  What uncertain means is the context's rules': they may tell a person,
  check with the outside, or make a new call, which has its own id.
- **Late answers.** An answer that comes after the call's result was
  stored, as uncertain or passed over, is dropped: `perform` says
  `Dropped(came)` with what came, and the driver counts it as `dropped`.
  What the outside did stands. Dropped answers mean a patience too short
  for the outside, or copies that stall; each one is an effect the
  context's rules never heard of, which a person may have to reconcile.
- **Choosing a patience.** An outside's patience (the `patience:` of
  `contract.outside`) is how long one call may take before it counts as
  lost: take the outside's own timeout, or its slowest normal call, with
  room to spare. The calling context hears every call's result within its
  patience after the call began, plus the time a copy takes to look for
  work (`longest_sleep` for a driver), as long as any copy runs. A longer
  patience waits longer after a copy dies mid-call; a shorter one drops
  more late answers. A call's partition waits while its call is out, as
  it waits for an ask.
- **Unreadable inputs.** A copy that cannot read a call's input does not
  begin it: the call is tried again after a pause and parks at
  `max_attempts`, like any work. Skipping it writes its result as passed
  over.

## Parked work

Parked work waits for a person, and holds back only the later lines of its
own partition, for its own reader.

1. List it: `system.parked(system)`, or `system.parked_in(context)` for a
   context's refusals of told commands in its own type. Each says why it parked and since
   when: a told command refused, a signal set aside (`SetAside`, with the
   rules' reason), a conflict, or the last failure of its tries.
2. Fix the cause: the receiver's code, its data, or what it waits for.
3. Either `system.retry(system, work)` to try it again, or
   `system.skip(system, work, by:, because:)` to pass it over. A skip is
   recorded with who and why; a skipped ask answers its asker, and a
   skipped call its caller, that it was passed over.

A call's result is stored before the calling context hears it, so
retrying a result the rules set aside, or crashed on, never calls the outside again. Neither does
anything else: a begun call is never performed again (see Outside
calls).

## Upgrading

- Change a message's format readers first. A contract has no version: an
  inbox has one command type and a topic one fact type, and each codec
  reads every format ever written and writes the latest. Deploy in two
  steps: first every copy with codecs that read the new format and still
  write the old one; then, once no copy runs without them, the copies that
  write it. Nothing is drained, and lines in flight in the old format are
  read as they are.
- That holds for every codec whose text another copy reads: commands,
  answers and refusals, facts, an outside's input and output, origins,
  the signals a context arms, and the codecs of stored states and workflow
  runs.
- Roll back only to a release whose codecs read every format already
  written.
- A copy that meets a body it cannot read writes nothing and answers
  `NotWritten(Undecodable)`. The work is counted, and after a pause it is
  offered to whichever copy takes it first, the same one or another; at
  `max_attempts` it is parked for every copy. Readers first means no copy
  meets one. If one did, `system.retry` the parked work once every copy
  reads the format.
- A codec may write an existing value anew. A command's record is matched
  by the command's value and a timer by its signal's, each read back with
  its codec: a command sent again under an older id answers from its
  record, and the same signal disarms or replaces a timer armed in an
  older format. A copy that cannot read a recorded command or an armed
  timer a turn needs answers `NotWritten(Undecodable)` for that turn and
  writes nothing, as for any body.
- The library's tables carry a version. A start refuses tables at another
  version; apply the migrations of the new release (`postgres.migrations`)
  with your migration tool before the new copies start. A version with no
  step from the one installed (the current one has none from any earlier
  version) is installed in a drained store.

## Retention

Nothing is deleted yet: lines, records and tracks stay in the store; the
reads above do not grow with them, but disk does. Retention is promised
and not built; it is built when a table's size asks for it. A system will
keep one duration, `keep`: the same id answers the same for at least
`keep`, and a line is kept until every reader has passed it (an ask or a
call, until its answer is passed too) and it is older than `keep`. The
sweep will run as ordinary work of each copy's driver. Your states are
yours: the library never deletes a state row.
