# Operating shire

How to run a system in production: copies, what to watch, what a person
does with parked work, how to upgrade, and what is kept. The rules behind each answer
are in [design.md](design.md).

## Running copies

- Run a `shire/driver` under your supervisor in every copy of the
  service: `driver.supervised(system, driver.defaults(), driver.real_time())`.
  A copy without a driver only sends commands; nothing it writes moves on
  until some copy's driver takes it.
- Start in this order: the backend's store (on Postgres, its pool under
  a supervisor of yours), then `system.start`, then a supervisor with the
  driver. `system.start` reads the store, and is your own call: with the
  store down at boot it answers an error, and your application decides
  whether to wait and try again or to exit. The driver's start reads
  nothing from the store, so its supervisor never sees a store outage:
  a driver whose store goes down, at boot or later, stays up and backs
  off (`driver.status` says so), and no restart is spent on it.

  ```gleam
  let assert Ok(system) = system.start(plan, on: backend)
  let name = process.new_name("shire_driver")
  let options = driver.Options(..driver.defaults(), name: Some(name))
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(
      driver.supervised(system, options, driver.real_time()),
    )
    |> static_supervisor.start
  ```

- A driver that dies is restarted by its supervisor, and the new one
  takes at once the work the old one had taken and not done: its claims
  belong to the started system, not to the process, and a system is
  offered its own claims again. Nothing is skipped, and nothing is
  applied twice. A call the old one began stays held for its outside's
  patience, and is never performed twice. A named driver is registered
  again under its name, so nudges reach the new one.
- `driver.stop` is final: the supervisor does not restart a driver that
  stopped. When the supervisor itself stops, the driver stops as
  `driver.stop` does, after the round it is in, and lets go of its work;
  give its child a shutdown timeout (`supervision.timeout`, 5 seconds by
  default) longer than a round takes, or a smaller `batch`. A round with
  an outside call in it may take the call's patience. A driver the
  supervisor has to kill holds back its work as a copy that dies does,
  and the performer it waited on is killed with it.
- A round performs its batch one piece at a time, and ends at the first
  piece the store fails: while the store is down, a driver answers
  `status` and `stop` after one failure, not after a whole batch. The
  calls in a round are performed one after another: while the driver
  waits on one, it does nothing else, for at most the call's patience
  (see Outside calls).
- Run one driver per started system. Two drivers of one started system
  are one copy, each offered the work the other claimed: both may perform
  a piece, which applies once and is stale the second time. That is
  wasted work, never a wrong result. A driver given a `name` refuses to
  start while another runs under it.
- Any number of copies may run on one store. `pending` claims what it
  offers to a copy for `Options.claim` (30 seconds by default); the other
  copies take other work. Throughput rises with copies while the store has
  room; on one store, short turns did not go faster with four copies than
  with two in the benchmarks, as copies still queue on a reader's places
  when they note and claim new work.
- A copy that dies, or lives and cannot finish its work (its store
  connections broken, say), holds back the work it claimed for at most
  one claim: a claim is never extended. That is by the backend's clock: should it
  step back, a claim or a pause taken before the step lasts its length
  plus the step back, and nothing fires early or twice. Nobody has to do anything: the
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
  `driver.nudge` brings a look forward; nudges that come while a look is
  already on its way add nothing to it. To run a copy's own new work at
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
- What a backend asks of its own store (its pools, its connections, its
  migrations) is in that backend's package.

## What to watch

`system.watch` reads these from indexes, never by scanning the store
(`sizes` is exact on the memory backend; a database backend may estimate
past a bound, as its package says):

| Field       | Says                                                                                 | Watch for                                             |
| ----------- | ------------------------------------------------------------------------------------ | ----------------------------------------------------- |
| `lag`       | per reader and source: lines behind, and how long the oldest waited                  | an age that grows: the copies cannot keep up          |
| `retrying`  | work being tried again after a pause                                                 | a count that stays up: a receiver or store down       |
| `parked`    | work parked for a person                                                             | anything above zero                                   |
| `sizes`     | per state machine and table: how many rows it holds                                  | open work (`calls`, `owed`) that keeps growing        |
| `held_back` | lines committed that the backend gives no reader yet, and how long the oldest waited | an age past what your longest transaction should take |

`lag` and `held_back` never count the same line. A line in `lag` can be
delivered now: if its age grows, the copies are too few, or its receiver
fails (`retrying`). A line in `held_back` waits for the backend, not for
the copies: on Postgres, for every write transaction on the server that
began before it to end, in any database, by any application (see the
Postgres package's design, Operating). Adding copies does not help; ending
or shortening that transaction does. `held_back` is `None` on the memory
backend, and briefly `Some` with a young age whenever turns commit while
other transactions are open: alert on its `oldest`, not on its presence.

`driver.status` says, per copy, how many rounds it took, what it performed
and settled, how many outside answers it dropped, how many rounds failed,
the last error and the backoff: watch for a last error that does not
clear, and for dropped answers (below).

## Outside calls

An outside call is performed at most once: the library never calls an
outside twice under one call id, and never calls again by itself. A copy
marks the call begun, in the store, before it calls; a copy that finds
it begun does not call.

- **The performer.** The function given to `system.performs` runs in a
  process of its own, one per call, which the copy that began the call
  waits on for at most the call's patience, counted from when it began
  the call, by the backend's clock: the same instant at which another
  copy may find the call lapsed. Past it, the process is killed and the
  call's result is uncertain (`what performs the call outlasted its
patience and was stopped`); what the process would have answered is
  dropped. A performer may block, link to processes, and crash: an exit
  or the death of a linked process is the call's uncertainty, as a
  crash is, and never stops the copy. It must not count on the process
  it runs in, which ends with the call, nor on the caller's: it reads
  nothing from the mailbox of the copy that waits. A killed call may
  still have reached the outside: an HTTP request whose answer never
  came may have been carried out.

- **Uncertain results.** A call's result is uncertain (`Refused(Uncertain
(reason))`) when the outside said so, when what performs it crashed
  (the reason says `what performs the call crashed: …`), outlasted its
  patience and was stopped, or when its
  patience lapsed with no result stored (`the call's patience lapsed with
no result stored`). The last one also follows a copy that died, or lost
  its store, while it called, and a copy that died between marking a call
  and calling it: then nothing was sent though the result is uncertain.
  What uncertain means is the state machine's rules': they may tell a person,
  check with the outside, or make a new call, which has its own id.
- **Late answers.** An answer that comes after the call's result was
  stored, as uncertain or passed over, is dropped: `perform` says
  `Dropped(came)` with what came, and the driver counts it as `dropped`.
  What the outside did stands. Dropped answers mean a patience too short
  for the outside, or copies that stall; each one is an effect the
  state machine's rules never heard of, which a person may have to reconcile.
- **Choosing a patience.** An outside's patience (the `patience:` of
  `contract.outside`) is how long one call may take before it counts as
  lost: take the outside's own timeout, or its slowest normal call, with
  room to spare. The calling state machine hears every call's result within its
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

1. List it: `system.parked(system)`, or `system.parked_in(state_machine)` for a
   state machine's refusals of told commands in its own type. Each says why it
   parked and since when: a told command refused, something heard or a timer set
   aside (`SetAside`, with the rules' reason), a conflict, or the last failure
   of its tries.
2. Fix the cause: the receiver's code, its data, or what it waits for.
3. Either `system.retry(system, work)` to try it again, or
   `system.skip(system, work, by:, because:)` to pass it over. A skip is
   recorded with who and why; a skipped ask answers its asker, and a
   skipped call its caller, that it was passed over.

Both answer `Ok(Nil)` only when they did what they say: the work was
still parked where it waits, and the retry offered it again, or the skip
passed it over, answered whoever waited and recorded who and why. They
answer `NotParked(work)`, and write nothing, when the work is not parked
there any more: it was never parked, it passed, another person retried or
skipped it first, or (a firing) its run dropped the deadline or declared
it at another instant since. Read `parked` again before acting further.
Two people acting on the same work at once get one `Ok(Nil)` between
them; whoever was asked or called hears one answer. `Unrecorded` means
the store did not answer, and nothing was written: act again.

A parked firing whose deadline the run drops or moves leaves the parked
list in the turn that drops or moves it: nothing is left for a person, and
the deadline moved fires at its new instant.

A call's result is stored before the calling state machine hears it, so
retrying a result the rules set aside, or crashed on, never calls the outside again. Neither does
anything else: a begun call is never performed again (see Outside
calls).

### A stored value that does not read

What a release can no longer read (a format its codec dropped, a row
written by hand) holds back only the work that needs it, which writes
nothing and parks after `max_attempts` with `NotWritten(Undecodable)` and
the codec's reason. A partition's state holds back every turn of the
partition that runs its rules; a line, its own delivery and the later lines of its place for
that reader; a recorded command, a repeat of its id; an answer owed, a
turn that settles one; a call's input, that call. Deploy a codec that
reads it and `retry`, or `skip` the parked work.

A timer row whose value does not read:

- Its own firing parks when due; `parked` lists it as the `Fire` of its
  row, whose signal is the text stored. `system.read` of its partition is
  `Unreadable` while the row is armed.
- Commands, deliveries and the other timers of the partition run, unless
  their turn arms or disarms a timer: that turn writes nothing, its reason
  `a timer row that may be the one named does not read: ...`, since the
  row may be the timer it names. Skipping the row's firing spends it, and
  such turns run again; until the row is due, only a codec that reads it
  helps.
- A workflow's moves run. A wait disarms the row and arms anew the
  deadline it may have been, its parked firing leaving the parked list. A
  wait that arms a deadline at the instant of such a row that already
  fired writes nothing, with that reason: it may be the same deadline,
  spent; only a codec that reads the row lets it run. A move that drops
  the deadline, or a rest, forgets the row.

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
  the timers a state machine arms, and the codecs of stored states, a
  workflow's among them.
- Roll back only to a release whose codecs read every format already
  written.
- A copy that meets a body it cannot read writes nothing and answers
  `NotWritten(Undecodable)`. The work is counted, and after a pause it is
  offered to whichever copy takes it first, the same one or another; at
  `max_attempts` it is parked for every copy. Readers first means no copy
  meets one. If one did, `system.retry` the parked work once every copy
  reads the format.
- A codec may write an existing value anew. A command's record is matched
  by the command's value and a timer by its own, each read back with
  its codec: a command sent again under an older id answers from its
  record, and an equal timer disarms or replaces a timer armed in an
  older format. A copy that cannot read a recorded command or an armed
  timer a turn needs answers `NotWritten(Undecodable)` for that turn and
  writes nothing, as for any body; what does not need it runs (see A
  stored value that does not read).
- A backend's tables carry a version. A start refuses tables at another
  version (`NotInstalled`, with the version expected and the one found,
  `None` when there are none). On Postgres a release whose tables changed
  is deployed in two moves: run `shire_postgres.install(pool, schema)` for
  each schema (or apply `shire_postgres.migrations(schema)` with your
  migration tool), as the role that owns the tables; then start the new
  copies, whose role needs no right to change tables, and stop the old
  ones. The copies of the previous release may run meanwhile: every write
  reads the version too, so from the moment a step commits they write
  nothing (a send answers `NotWritten(Unavailable)`; `perform`,
  `pending`, `release`, a person's `retry` or `skip` answer the store
  error "the tables are at version N, and this copy reads and writes
  version M"; a driver backs off and keeps that as its `last_error`),
  and what they had taken goes to the new copies once their claims
  lapse. A step waits for the writes in flight to end (a turn ends within
  its pool's checkout limit), and the writes that come while it runs
  wait for it: apply a step that rewrites large tables when that pause
  of every write of the schema is acceptable. A new copy that runs before
  the step is refused the same way, and writes once it commits.
  `install` is safe to run from several places at once, and to run
  again. What a refusal means:
  - `NotInstalled` with `found` below `expected`, or that store error
    with the tables' version below this copy's: the tables were not
    upgraded yet; run `install`.
  - `NotInstalled` with `found` above `expected`, that store error with
    the tables' version above this copy's, or `install` answering
    `NewerThanKnown`: the store was upgraded by a later release. Never
    roll back past it: deploy that release or a later one, and stop the
    copies of this one.
  - `OlderThanKnown`: the tables predate the first version a deployed
    store can hold; no step exists from them.
  - `HalfInstalled`, or `NotInstalled` with `found` `None` on a schema
    that holds the library's tables: an install applied in part, or the
    version removed by hand. Nothing was changed; a person decides.
  - `InstallFailed`: the database refused or did not answer; the tables
    stay at the last version recorded, and `install` may be run again.

## What is kept

History is kept: records, lines, timers, and the tracks of work a person
parked or skipped, so an id answers the same for ever. What the library
needed only while work was open is deleted when the work closes: an
answer owed once settled, an outside call's row once its result is stored
or skipped, and the count of a piece of work's tries once it passes (a
firing's, also once its run disarms its timer or arms it anew, parked or
not).
Nothing else is deleted, by age or otherwise; [design.md](design.md) says
why counters, timers, states and reading positions never may be. Your
states are never deleted, whether your storage keeps them or the library's
documents do.

So disk grows with history. `send`, `pending`, `perform`, `watch`, `owed`,
`read` and `next_wake` read only what is open, or one row by its key, and
do not grow with it. These do: `reconcile` reads every line and timer,
`unrouted` every line, `parked` and `skipped` every skip, and a
completion that comes after its call's result was stored reads its
partition's lines. Watch `sizes` in `system.watch` to see what each state
machine holds. Moving old history out (the lines every reader has passed,
behind a floor no reader goes below) is not built.
