# canton: design

The accepted design of the public API. Where the code and this document
disagree, one of them is wrong: say so, do not patch around it.

## The rule every choice follows

The best abstraction wins: the simplest one that captures the most
invariants and makes invalid states unrepresentable. The cost of changing
code is never an argument against it.

Design rules that follow:

- `decide` returns effects and never performs them. Effects are plain data
  and hold no functions.
- Time comes only from the backend's clock.
- Every input and output goes through the one backend port.
- Nothing in `src/` spawns a process per unit of work, sleeps, or reads a
  wall clock. Work is offered (`pending`) and performed (`perform`) one
  step at a time; loops and the simulation are drivers over those two.
- Errors and reasons are types. Free text appears only as a detail inside a
  typed variant.

## The parts an author meets

| Part       | What it is                                                    | Module             |
| ---------- | ------------------------------------------------------------- | ------------------ |
| `Decider`  | pure rules: `decide` and `evolve`                             | `canton`           |
| contract   | what a context accepts, answers and announces, with codecs    | `canton/contract`  |
| `Storage`  | `load` and `save` on the author's own tables                  | `canton/storage`   |
| context    | a decider, its storage and its contract                       | `canton`           |
| system     | contexts started on a backend, stepped, and their parked work | `canton/system`    |
| backend    | where turns, the outbox and timers live: memory or Postgres   | `canton/memory`, … |
| `Workflow` | a decider whose every wait has a deadline                     | `canton/workflow`  |

`canton` holds only what rules are written with and imports nothing that
runs. `canton/system` holds running.

## 1. The decider

```gleam
pub type Decider(state, command, change, refusal) {
  Decider(
    decide: fn(state, command) -> Decision(command, change, refusal),
    evolve: fn(state, change) -> state,
  )
}

pub type Decision(command, change, refusal) {
  Accept(changes: List(change), effects: List(Effect(command)))
  Refuse(refusal)
  /// Cannot be decided until something else arrives. Nothing is written.
  Defer(reason: String)
}

pub opaque type Effect(command)

pub fn announce(topic: Topic(fact), fact: fact) -> Effect(command)
pub fn tell(to: Inbox(other, answer, refusal), command: other) -> Effect(command)
pub fn ask(to: Inbox(other, answer, refusal), command: other) -> Effect(command)
pub fn call(outside: Outside(input, output), input: input) -> Effect(command)
/// Fire `command` in this partition after `after`.
pub fn arm(after: Duration, command: command) -> Effect(command)
pub fn disarm(command: command) -> Effect(command)
```

- There is no `answer` effect. An answer is declared once per context
  (section 4), so a decider behaves the same however its command arrived.
- A timer is identified by the command it fires. Arming the same command
  again replaces its due time; `disarm` names the command. There are no
  timer keys.
- Two equal effects compare equal with `==`, so a decider is tested by
  comparing `Decision` values, with no backend.

## 2. The contract

```gleam
pub opaque type Name
pub opaque type Partition
pub opaque type Id                              // a caller's id for one command
pub type Codec(a) { Codec(encode: fn(a) -> String, decode: fn(String) -> Result(a, DecodeError)) }

/// What a context accepts, what it answers an accepted command with, and
/// what it refuses with.
pub opaque type Inbox(command, answer, refusal)
pub fn inbox(of: Name, version: Int, commands: Codec(command),
  key: fn(command) -> Partition,
  answers: Codec(answer), refusals: Codec(refusal)) -> Inbox(command, answer, refusal)

pub opaque type Topic(fact)
pub fn topic(of: Name, kind: String, version: Int, codec: Codec(fact),
  about: fn(fact) -> Partition) -> Topic(fact)

pub opaque type Outside(input, output)
pub type Uncertain { Uncertain(reason: String) }
```

- A command names its own partition through its inbox: it cannot be sent
  to the wrong one.
- The inbox carries the answer and refusal codecs, so an asker cannot pair
  an inbox with the wrong answer type.
- An id a caller gives and an id the library derives for a delivery or a
  timer are different constructors of `Id`: they cannot collide.

## 3. Storage

```gleam
pub type Storage(state, command, change) {
  Storage(
    load: fn(Turn, Need(command)) -> Result(state, LoadError),
    save: fn(Turn, state, List(change)) -> Result(Nil, SaveError),
  )
}
pub type Need(command) { For(command)  Whole }
pub opaque type Turn
```

`load` of a partition that holds nothing returns the initial state: the
storage owns it, and nothing else is given one. `canton/memory.storage`
holds states as values for any decider; `canton/postgres.document` keeps a
partition's state as one row.

`canton/testing.storage_conforms(storage:, decider:, initial:, commands:,
on:, context:, partition:) -> Result(Nil, Mismatch)` checks an author's
storage against the decider on a real backend. After each command, a
`Whole` load must equal the fold of `evolve`. A `For(command)` load may
hold less than the whole state, so it is checked by what it makes the
rules decide: the decision must be the one the whole state gives.

## 4. A context

```gleam
pub fn context(
  decider: Decider(state, command, change, refusal),
  storage: Storage(state, command, change),
  accepts: Inbox(command, answer, refusal),
  answer: fn(command, List(change)) -> answer,
  hears: List(Hearing(command)),
) -> Definition(state, command, refusal)

pub fn on_fact(topic: Topic(fact), as_command: fn(fact) -> command) -> Hearing(command)
/// The answer to something this context asked: the partition that asked,
/// what it asked, and what came back.
pub fn on_answer(
  to: Inbox(other, answer, refusal),
  as_command: fn(Partition, other, Result(answer, refusal)) -> command,
) -> Hearing(command)
pub fn on_result(
  outside: Outside(input, output),
  as_command: fn(Partition, input, Result(output, Uncertain)) -> command,
) -> Hearing(command)
```

- The context's name is its inbox's.
- `answer` is a pure function of an accepted command and its changes. The
  library sends it only when someone asked; a refusal reaches the asker as
  the same typed refusal a direct caller gets. Both are written in the
  receiver's own turn.
- A turn that asks an inbox, or calls an outside, for which the context
  declared no hearing is a defect of the rules: nothing is written.
- Fact edges are derived from `on_fact` hearings. There is no second
  declaration to disagree with them; `system.edges` returns the graph.

```gleam
pub type Answer(refusal) {
  Applied
  Refused(refusal)
  /// This id was used before for other content.
  Conflict
  /// Certain: nothing was written. Try again later with the same id.
  NotWritten(why: NotWritten)
  /// Not known: it may have been saved. Ask again with the same id.
  Unknown(why: Unknown)
}
pub type NotWritten { Deferred(reason: String)  Busy  Unavailable  Crashed(reason: String)  Undecodable(reason: String) }
pub type Unknown { CommitUnanswered(detail: String) }
```

One answer type. Whether a refusal is an outcome follows from how the
command arrived: from a direct caller or an ask, yes; from a fact, a tell,
an answer, a result or a timer, no, and it is parked for a person.

## 5. A system

```gleam
// canton/system
pub fn system() -> Plan
pub fn add(plan: Plan, definition: Definition(s, c, r)) -> #(Plan, Handle(s, c, r))
/// Who performs an outside call. The id is the call's own, for the
/// outside's idempotency.
pub fn performs(plan: Plan, outside: Outside(input, output),
  with: fn(Id, input) -> Result(output, Uncertain)) -> Plan
pub fn edges(plan: Plan) -> List(Edge)
pub fn start(plan: Plan, on: Backend) -> Result(System, List(Problem))
pub fn start_with(plan: Plan, on: Backend, options: Options) -> Result(System, List(Problem))
pub fn get(system: System, handle: Handle(s, c, r)) -> Result(Context(s, c, r), GetError)

pub fn send(ctx: Context(s, command, refusal), id: Id, command: command) -> Answer(refusal)
pub fn read(ctx: Context(state, c, r), partition: Partition) -> Result(state, LoadError)
/// The timers a partition has armed, with when each is due.
pub fn armed(ctx: Context(s, command, r), partition: Partition) -> Result(List(Armed(command)), LoadError)

pub fn pending(system: System) -> Result(List(Work), StoreError)
pub fn perform(system: System, work: Work) -> Done
pub fn settle(system: System) -> Result(Int, StoreError)

pub fn parked(system: System) -> Result(List(ParkedWork), StoreError)
pub fn skipped(system: System) -> Result(List(SkippedWork), StoreError)
pub fn unrouted(system: System) -> Result(List(Unrouted), StoreError)
pub fn retry(system: System, work: Work) -> Result(Nil, AsideError)
pub fn skip(system: System, work: Work, by: String, because: String) -> Result(Nil, AsideError)

pub fn reconcile(system: System, grace: Duration, invariants: List(Invariant)) -> Result(Report, StoreError)
```

`Options` are `max_attempts`, `pause` and `longest_pause`. A start reports
every `Problem` at once: a fact cycle, two contexts with one name, a
hearing for a context that is not there, one thing heard twice, an outside
nobody performs or performed twice, tables not installed, a store that does
not answer, options that make no sense.

- A context reads each source partition's lines in order: the facts it
  hears and the lines addressed to it (tells, asks, answers), and its own
  calls. Each reading context keeps its own place per source partition, so
  parked work holds back only the later lines of that partition for that
  reader. A new listener starts from the beginning.
- A delivery's turn commits in the receiver's partition under an id derived
  from the line and the reader; the reader's place moves in a later write.
  A crash between the two is safe, because the turn finds its id recorded.
- An ask is answered in the receiver's own commit. An answer whose ask the
  reader never made is parked at once.
- An outside call is performed outside any transaction, then its result is
  delivered as a command to the partition that called. It may be performed
  more than once; the first result committed stands, and applies once.
- A timer instance is its partition, its command and a generation that
  rises on every arming. A firing runs only if its instance is still the
  armed one, checked under the partition's lock.
- One rule decides what becomes of any delivery, timer or result:

  | Answer                                           | Owed an answer | Becomes                                    |
  | ------------------------------------------------ | -------------- | ------------------------------------------ |
  | `Applied`                                        | any            | settled                                    |
  | `Refused`, `Conflict`                            | yes            | settled: the refusal was recorded and sent |
  | `Refused`, `Conflict`                            | no             | parked at once                             |
  | `NotWritten(Busy \| Unavailable)`, `Unknown`     | any            | tried again after a pause, never parked    |
  | `NotWritten(Deferred \| Crashed \| Undecodable)` | any            | counted; parked at `max_attempts`          |

- A person's skip moves the place and records who and why in one
  transaction.
- A listing never hides a store failure behind an empty list.
- **Copies.** Any number of copies of a system may run on one backend.
  Nothing is claimed: two copies may do the same piece of work, and its
  outcome applies once, through the derived ids. A second copy costs
  duplicated turns and reads, never a wrong result.
- A fact cycle is refused at start. Contexts that tell each other forever
  are not detected: a driver bounds its steps.

The reconciliation reads only. Its `Report` holds the violations and,
apart from them, what is parked, skipped or still being tried: work with a
person is not a violation. A `Violation` names exactly what and where: a
line lost; a result lost; an ask unanswered, or answered twice; an answer
without its ask; a timer overdue past the grace, or spent without having
fired; a skip that did not pass; a line nobody reads; a state that does
not load; a broken business invariant. An `Invariant` is a named check
over a `View` of the states of the partitions the caller names.

## 6. A workflow

```gleam
pub type Workflow(state, command, refusal) {
  Workflow(initial: state, step: fn(state, command) -> Result(Next(state, command), refusal))
}
pub type Next(state, command) {
  Wait(state: state, within: Duration, timeout: command, effects: List(Effect(command)))
  End(state: state, effects: List(Effect(command)))
}
pub type Run(state, command) { Run(state: state, standing: Standing(command)) }
pub type Standing(command) { NotStarted  Waiting(within: Duration, timeout: command)  Ended }
pub fn not_started(workflow) -> Run(state, command)
pub fn decider(workflow: Workflow(state, command, refusal))
  -> Decider(Run(state, command), command, Moved(state, command), refusal)
```

- A wait cannot be built without its deadline and the command the deadline
  fires. A workflow is a decider; there is no second runtime. The storage
  of a workflow's context is given `not_started(workflow)`.
- A run records the timeout it waits on, so it can tell its own deadline
  from any other command and a screen can show it (`system.armed` gives
  when it is due).
- Entering a wait arms its deadline after the step's own effects; leaving
  it disarms it. After the end nothing of the run's is armed.
- A deadline armed by an earlier move never reaches `step`, even when both
  waits name the same timeout: the earlier instance is no longer the armed
  one.
- A current deadline that `step` refuses is armed again, never forgotten.
- A command that leaves the run in the same wait does not restart the
  deadline; the deadline firing into the same wait does.
- After the end every command is accepted and changes nothing (see Open).

## 7. Backends and testing

- `canton/memory`: `backend(clock)`, a manual clock, `storage`, `snapshot`,
  `stop`.
- `canton/postgres`: a store per context (its pool and its schema; a
  context may have its own database). One transaction per turn under the
  partition row's lock. Each context's role needs grants on its own schema
  only; reading a source goes through the source's own store. The
  library's tables are migration text an application applies
  (`migrations(schema)`); a start refuses tables that are missing or at
  another version.
  - "Busy" is exact: the lock timeout is set inside the lock statement.
  - An overrun after the lock is bounded by the pool's own checkout limit;
    there is no watchdog process.
  - Whether the commit was sent decides the answer: any failure before it
    is certain (nothing written); a commit sent and unanswered is
    `Unknown`.
  - Outside a turn, a bookkeeping write that fails may have been done;
    each is idempotent, so doing it again is safe.
- `canton/simulation`: a seeded scheduler over `pending` and `perform`, on
  the memory backend and its manual clock by default (`run_on` takes
  another backend). It chooses the order, repeats work, performs stale
  work, resends commands, advances the clock, and injects the failures a
  real backend produces: a lost commit, a lost commit reply, a refused
  turn, failed reads, bookkeeping lost or done with its answer lost, and
  outside calls that answer uncertain, crash, or are performed twice. A
  script is the outside world as data: commands, clock advances, a
  person's retries and skips. After the script the run must come to rest;
  then the reconciliation and the scenario's invariants are checked. A
  failure carries its seed and its trace, replays exactly, and can be
  shrunk.
- Decision points and job queues are integration packages outside the core.

## 8. What is refused by design

- A command over two partitions of one context: use a message.
- A recurring timer primitive: a decider arms the next one.
- Ordering across partitions.
- Read-your-writes across contexts. Within a context, `read` after
  `Applied` sees it.
- Event sourcing, replayed workflows, transactions across contexts, a
  process per partition.

## 9. Open

1. After a workflow ends, a direct caller's command answers `Applied`
   though nothing happened. A stricter shape may exist.
2. `Defer`: kept while a listener that waits for another fact needs it.
3. A supervised driver over `pending` and `perform` is not built.
4. Relay throughput, backpressure and retention: the benchmarks decide.
5. A system reads every member's store itself: contexts split across
   services are not supported.
6. The pool library keeps a dead connection after the server closes one.
7. The name.
