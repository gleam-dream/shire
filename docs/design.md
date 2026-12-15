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
holds states as values for any decider. `canton/testing.storage_conforms`
checks an author's storage against the decider: after any sequence of
commands, `load` equals the fold of `evolve`.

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
pub fn get(system: System, handle: Handle(s, c, r)) -> Result(Context(s, c, r), GetError)

pub fn send(ctx: Context(s, command, refusal), id: Id, command: command) -> Answer(refusal)
pub fn read(ctx: Context(state, c, r), partition: Partition) -> Result(state, LoadError)

pub fn pending(system: System) -> Result(List(Work), StoreError)
pub fn perform(system: System, work: Work) -> Done
pub fn settle(system: System) -> Result(Int, StoreError)

pub fn parked(system: System) -> Result(List(ParkedWork), StoreError)
pub fn retry(system: System, work: Work) -> Result(Nil, AsideError)
pub fn skip(system: System, work: Work, by: String, because: String) -> Result(Nil, AsideError)
```

- A context reads each source partition's lines in order: the facts it
  hears and the lines addressed to it (tells, asks, answers). Each reading
  context keeps its own place per source partition, so parked work holds
  back only the later lines of that partition for that reader. A new
  listener starts from the beginning.
- A delivery's turn commits in the receiver's partition under an id derived
  from the line and the reader; the reader's place moves in a later
  transaction. A crash between the two is safe, because the turn finds its
  id recorded.
- An outside call is performed outside any transaction, then its result is
  delivered as a command to the partition that called. It may be performed
  more than once; its result applies once.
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
- A fact cycle is refused at start. Contexts that tell each other forever
  are not detected: a driver bounds its steps.

## 6. A workflow

```gleam
pub type Workflow(state, command, refusal) {
  Workflow(initial: state, step: fn(state, command) -> Result(Next(state, command), refusal))
}
pub type Next(state, command) {
  Wait(state: state, within: Duration, timeout: command, effects: List(Effect(command)))
  End(state: state, effects: List(Effect(command)))
}
pub fn decider(workflow: Workflow(state, command, refusal))
  -> Decider(Run(state), command, Moved(state), refusal)
```

A wait cannot be built without its deadline and the command the deadline
fires. A workflow is a decider; there is no second runtime. A deadline
armed by an earlier move never reaches `step`. A current deadline that
`step` refuses is armed again, never forgotten.

## 7. Backends and testing

- `canton/memory`: `backend(clock)`, a manual clock, `storage`, `snapshot`.
- `canton/postgres`: one transaction per turn under the partition row's
  lock. "Busy" comes from a lock timeout set inside the lock statement; a
  client-side deadline, below the pool's own checkout limit, bounds an
  overrun; a lost commit reply is `Unknown`.
- `canton/simulation`: a seeded scheduler over `pending` and `perform` on
  the memory backend and its clock. It chooses the order, repeats work,
  drops and delays, crashes between a turn and its bookkeeping, and makes
  outside calls answer uncertain. The reconciliation runs after every run,
  and a failure replays from its seed.
- `system.reconcile(system, invariants)`: every line has an outcome or is
  with a person, and each context's own invariants hold.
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

1. `Unknown(why)`: its variants are settled with the Postgres backend,
   where the cases are concrete.
2. `Defer`: kept while a listener that waits for another fact needs it.
3. Relay throughput and backpressure: the benchmarks decide.
4. The name.
