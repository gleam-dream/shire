# canton: public API draft

Status: a draft for the owner's ruling. Signatures only; no code exists yet.
Each section ends with the choices it makes. Section 8 lists what is still
open.

## 1. The parts an author meets

| Part       | What it is                                                             | Who writes it |
| ---------- | ---------------------------------------------------------------------- | ------------- |
| `Decider`  | pure rules: `decide` and `evolve`                                      | the author    |
| `Storage`  | `load` and `save` on the author's own tables                           | the author    |
| contract   | the commands a context accepts and the facts it announces, with codecs | the author    |
| `Context`  | a decider, its storage and its contract, started on a backend          | the library   |
| `System`   | contexts and the edges between them, checked at start                  | the library   |
| `Backend`  | where turns, the outbox and timers live: Postgres or memory            | the library   |
| `Workflow` | a decider whose every wait has a deadline                              | the author    |

The prototype's author-facing vocabulary was about 30 types and up to 7 type
parameters. This draft aims at these seven parts and at most 4 parameters.

## 2. The decider

```gleam
pub type Decider(state, command, change, refusal) {
  Decider(
    decide: fn(state, command) -> Decision(command, change, refusal),
    evolve: fn(state, change) -> state,
  )
}

pub type Decision(command, change, refusal) {
  /// The changes to apply and the effects to perform, in one commit.
  Accept(changes: List(change), effects: List(Effect(command)))
  /// A decided "no", recorded when an answer is owed.
  Refuse(refusal)
  /// Cannot be decided until something else arrives. Nothing is written.
  Defer(reason: String)
}
```

`decide` never performs an effect. It returns them:

```gleam
pub opaque type Effect(command)

/// Announce a fact to whoever listens.
pub fn announce(topic: Topic(fact), fact: fact) -> Effect(command)
/// Tell another context to do something; no answer comes back.
pub fn tell(to: Inbox(other), command: other) -> Effect(command)
/// Ask another context. Its answer comes back as the command the context
/// declared for this inbox (`on_answer`, section 5).
pub fn ask(to: Inbox(other), command: other) -> Effect(command)
/// Answer the ask this command came from. Outside an ask it is refused at
/// the turn, never silently dropped.
pub fn answer(answers: Answers(answer, refusal), value: answer) -> Effect(command)
/// Fire `command` in this partition after `after`. Arming a key again
/// replaces it.
pub fn arm(key: String, after: Duration, command: command) -> Effect(command)
pub fn disarm(key: String) -> Effect(command)
/// Call the outside. Its result comes back as the command the context
/// declared for this outside (`on_result`, section 5).
pub fn call(outside: Outside(input, output), input: input) -> Effect(command)
```

Choices:

- `out` and `encode_out` go: effects are built from typed handles, so a
  decider's tests compare `Decision` values with `==`.
- A timer carries the typed command it fires. `on_timer: fn(String) ->
Result(command, String)` goes, and with it the rule, held only by a
  comment, that a key keeps one meaning forever.
- Effects are pure data: no effect holds a function. How an answer or an
  outside result becomes a command is declared once per context (section
  5), and the library hands back the command that was asked beside its
  answer. Request names matched as strings on reply go.

## 3. Storage

```gleam
pub type Storage(state, command, change) {
  Storage(
    load: fn(Turn, Need(command)) -> Result(state, LoadError),
    save: fn(Turn, state, List(change)) -> Result(Nil, SaveError),
  )
}

/// What a load is for: one command (load only what it needs), or a query.
pub type Need(command) {
  For(command)
  Whole
}

/// One turn of one partition: its partition and, on Postgres, its
/// transaction. Opaque; only the library opens one, always under the
/// partition's lock.
pub opaque type Turn
pub fn partition(turn: Turn) -> Partition
```

```gleam
// canton/postgres
pub fn connection(turn: Turn) -> pog.Connection

// canton/memory: a storage for any decider, holding states as values.
pub fn storage(initial: state, decider: Decider(state, c, ch, r)) -> Storage(state, c, ch)

// canton/testing: the author's SQL storage agrees with the decider.
// For any sequence of commands: load after save equals the fold of evolve.
pub fn storage_conforms(storage, decider, initial, commands: List(command)) -> Result(Nil, Mismatch)
```

Choices:

- `need` goes as a type parameter: `load` receives the command itself.
- The author's SQL is the one part the memory twin cannot run. The
  conformance check is what ties it to the decider, on Postgres.
- `LoadError` and `SaveError` are types, not strings.

## 4. The contract

A package per context, depended on by whoever talks to it.

```gleam
pub opaque type Name                       // a context's name
pub opaque type Partition                  // a partition's key
pub opaque type Inbox(command)             // commands a context accepts
pub opaque type Topic(fact)                // a fact it announces
pub opaque type Answers(answer, refusal)   // what an ask is answered with, or refused with

pub fn inbox(of: Name, version: Int, codec: Codec(command),
  key: fn(command) -> Partition) -> Inbox(command)
pub fn topic(of: Name, kind: String, version: Int, codec: Codec(fact),
  about: fn(fact) -> Partition) -> Topic(fact)
```

Choices:

- A command names its own partition through its inbox. A caller cannot send
  a command to the wrong partition.
- Versions are part of the handle. The count of messages still unread per
  version comes from the backend.

## 5. A context

```gleam
pub fn context(
  name: Name,
  decider: Decider(state, command, change, refusal),
  storage: Storage(state, command, change),
  initial: state,
  accepts: Inbox(command),
  refusals: Codec(refusal),
  hears: List(Hearing(command)),
) -> Definition(state, command, refusal)

/// What a context hears from others, as its own command.
pub fn on_fact(topic: Topic(fact), as_command: fn(fact) -> command) -> Hearing(command)

/// The answer to something this context asked, as its own command: the
/// partition that asked, what it asked, and what came back.
pub fn on_answer(
  to: Inbox(other),
  answers: Answers(answer, refusal),
  as_command: fn(Partition, other, Result(answer, refusal)) -> command,
) -> Hearing(command)
/// The result of an outside call, the same way.
pub fn on_result(
  outside: Outside(input, output),
  as_command: fn(Partition, input, Result(output, Uncertain)) -> command,
) -> Hearing(command)
```

A context that asks or calls without declaring the matching hearing is
refused at start, as a `Problem`.

A started context is `Context(state, command, refusal)`:

```gleam
/// One command, in a turn of its partition.
pub fn send(ctx: Context(s, command, refusal), id: Id, command: command) -> Answer(refusal)
/// A query: the partition's state, outside any turn.
pub fn read(ctx: Context(state, c, r), partition: Partition) -> Result(state, Unavailable)

pub type Answer(refusal) {
  Applied
  Refused(refusal)
  /// This id was used before for other content.
  Conflict
  /// Certain: nothing was written. Try again later with the same id.
  NotWritten(why: NotWritten)
  /// Not known: it may have been saved. Ask again with the same id.
  Unknown(why: String)
}

pub type NotWritten {
  Deferred(reason: String)
  Busy          // the partition stayed locked
  Unavailable   // the store did not answer before anything was sent
  Crashed(reason: String)
  Undecodable(reason: String)
}
```

Choices:

- One answer type. The prototype's 16 outcome types reduce to this one for
  authors; what a relay does with an answer (settle, try again, park) is one
  total function inside the library, over this type and the kind of message.
- `refusable: Bool` goes. Whether a refusal is an outcome follows from how
  the command arrived: from a surface or an ask, yes; from a fact, a tell,
  a reply or a timer, no, and the library parks it.
- A refusal is stored through its codec, so a duplicate of a refused
  command answers the same typed refusal, not its text.
- The wiring every context repeated (three show functions, two tables
  records, a runtime record) is this one call.

## 6. A system

```gleam
pub fn system() -> Plan
pub fn add(plan: Plan, definition: Definition(s, c, r)) -> #(Plan, Handle(s, c, r))
pub fn listens(plan: Plan, to: Name, from: Name, topics: List(AnyTopic)) -> Plan
pub fn start(plan: Plan, on: Backend) -> Result(System, List(Problem))
pub fn get(system: System, handle: Handle(s, c, r)) -> Context(s, c, r)

pub type Problem {
  Cycle(through: List(Name))
  UndeclaredTopic(listener: Name, sender: Name, kind: String)
  UnknownContext(Name)
  NotInstalled(context: Name, expected: Int, found: Option(Int))
}
```

Ask and reply edges are derived from the inboxes a decider's effects use;
only fact edges are declared.

```gleam
// canton/postgres
pub fn backend(config: Config) -> Backend
// canton/memory
pub fn backend(clock: Clock) -> Backend

// Running. In production, supervised loops; nothing else spawns.
pub fn supervised(system: System, options: Options) -> actor.StartResult(Running)

// Step by step, for tests and the simulation: nothing spawns.
pub fn pending(system: System) -> List(Work)        // deliveries and timers that could run now
pub fn perform(system: System, work: Work) -> Done
pub fn settle(system: System) -> Int                // perform until nothing is pending
```

```gleam
// canton/simulation
pub fn run(build: fn(Backend) -> System, seed: Int, script: Script, faults: Faults) -> Result(Report, Failure)
```

The seeded scheduler chooses among `pending`, and injects duplicates,
crashes between steps, lost replies, late timers and uncertain outside
calls. The reconciliation runs after every run. A failure replays from its
seed.

```gleam
pub fn reconcile(system: System, invariants: List(Invariant)) -> Report
```

Choices:

- One port, two backends. The turn algorithm, the relay step, the timer
  step, the cycle check and the reconciliation are written once, above the
  port.
- Time comes only from the backend's clock.
- The relay and timers are driven by `pending` and `perform`. The
  supervised loops are a thin driver over the same two functions.

## 7. A workflow

```gleam
pub type Workflow(state, command, refusal) {
  Workflow(
    initial: state,
    step: fn(state, command) -> Result(Next(state, command), refusal),
  )
}

pub type Next(state, command) {
  /// Wait in `state` for at most `within`; then `timeout` fires.
  Wait(state: state, within: Duration, timeout: command, effects: List(Effect(command)))
  /// The run is over.
  End(state: state, effects: List(Effect(command)))
}

pub fn decider(workflow: Workflow(state, command, refusal))
  -> Decider(Run(state), command, Moved(state), refusal)
```

Choices:

- A wait cannot be built without its deadline and the command the deadline
  fires.
- A workflow is a decider. It runs as any context does; there is no second
  runtime.
- A deadline armed by an earlier move never reaches `step`: the library
  numbers the moves.
- Decision points and job queues stay outside the core, as integration
  packages (`integrations/canton_decisions`, `integrations/canton_grind`)
  that provide an `Outside` and a workflow state helper.

## 8. Open questions

1. **Settled: effects hold no functions.** A context declares once how
   each answer and each outside result becomes its command (`on_answer`,
   `on_result`). The alternative, re-running `decide` to find the function
   again, is replay, which was rejected.
2. **`Defer`.** Is "not yet" a decision an author needs, or only what a
   listener says when a fact arrives before what it depends on? If the
   second, it could be a `Hearing` concern and leave `Decision`.
3. **`read` and `Need.Whole`.** Queries could instead be entirely the
   author's SQL, with `read` only on the memory backend. The draft keeps
   `read` so a scenario runs unchanged on both backends.
4. **A turn's deadline.** The prototype spawns a process per turn to kill
   it. Postgres's `lock_timeout` and `statement_timeout`, set per
   transaction, may give `Busy` and `Unknown` without a process. Needs a
   spike on what the pool does with the connection afterwards.
5. **Relay throughput.** One loop per context halved throughput in the
   prototype. The port should let a relay deliver many partitions at once
   while keeping order within one; the bench decides the shape.
6. **Positions the draft takes by refusing**, each to be confirmed:
   - a command over two partitions of one context: not expressible; use a
     message between them;
   - recurring timers: no primitive; a decider arms the next one;
   - ordering across partitions: none;
   - read-your-writes across contexts: none; within a context, `read`
     after `Applied` sees it;
   - backpressure: a bounded claim and `Busy`, measured before more.
7. **The name.** `canton` is a working name.

## 9. Two contexts on paper

### A limit with holds

```gleam
pub type State { State(limit: Int, holds: Dict(String, Hold)) }
pub type Hold { Held(amount: Int)  Used(amount: Int) }

pub type Command {
  SetLimit(account: String, limit: Int)
  Place(account: String, hold: String, amount: Int)
  Confirm(account: String, hold: String)
  Expire(account: String, hold: String)
}
pub type Change { LimitSet(Int)  Placed(String, Int)  Confirmed(String)  Ended(String) }
pub type Refusal { OverLimit(available: Int)  NoSuchHold }

fn decide(state: State, command: Command) -> Decision(Command, Change, Refusal) {
  case command {
    Place(account, hold, amount) ->
      case available(state) >= amount {
        False -> Refuse(OverLimit(available(state)))
        True ->
          Accept([Placed(hold, amount)], [
            canton.answer(contract.placed, Nil),
            canton.arm("expire:" <> hold, duration.minutes(30), Expire(account, hold)),
          ])
      }
    Expire(_, hold) ->
      case dict.get(state.holds, hold) {
        Ok(Held(_)) -> Accept([Ended(hold)], [canton.announce(contract.hold_ended, hold)])
        _ -> Accept([], [])          // fired late: changes nothing
      }
    ..
  }
}

pub fn definition(storage) {
  canton.context(
    name: contract.name, decider: Decider(decide:, evolve:), storage:,
    initial: State(0, dict.new()), accepts: contract.inbox,
    refusals: contract.refusals, hears: [],
  )
}

// A test, with no database:
pub fn a_hold_over_the_limit_is_refused_test() {
  assert decide(State(100, dict.new()), Place("a", "h1", 150))
    == Refuse(OverLimit(100))
}
```

### An approval that waits on a person

```gleam
pub type State { Asked(amount: Int)  WithAPerson(amount: Int)  Approved  Declined(by: String) }

pub type Command {
  Open(run: String, amount: Int)
  Recommended(run: String, Result(Verdict, Uncertain))
  PersonSaid(run: String, by: String, approve: Bool)
  ModelLate(run: String)
  PersonLate(run: String)
}

fn step(state, command) {
  case state, command {
    Start, Open(run, amount) ->
      Ok(Wait(Asked(amount), duration.seconds(30), ModelLate(run), [
        canton.call(model, amount),
      ]))
    Asked(amount), Recommended(_, Ok(Approve)) if amount <= 100 ->
      Ok(End(Approved, [canton.announce(contract.approved, amount)]))
    Asked(amount), Recommended(run, _) | Asked(amount), ModelLate(run) ->
      Ok(Wait(WithAPerson(amount), duration.days(3), PersonLate(run), []))
    WithAPerson(amount), PersonSaid(_, _, True) ->
      Ok(End(Approved, [canton.announce(contract.approved, amount)]))
    WithAPerson(_), PersonSaid(_, by, False) -> Ok(End(Declined(by), []))
    WithAPerson(amount), PersonLate(run) ->
      Ok(Wait(WithAPerson(amount), duration.days(3), PersonLate(run), [
        canton.announce(contract.overdue, run),
      ]))
    _, _ -> Error(NotExpected)
  }
}
```

The context declares once how the model's result becomes its command:

```gleam
canton.on_result(model, fn(run, _amount, result) {
  Recommended(canton.partition_text(run), result)
})
```
