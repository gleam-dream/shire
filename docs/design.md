# shire: design

The accepted design of the public API. Where the code and this document
disagree, one of them is wrong: say so, do not patch around it.

## The rule every choice follows

The best abstraction wins: the simplest one that captures the most
invariants and makes invalid states unrepresentable. The cost of changing
code is never an argument against it.

Design rules that follow:

- `decide`, `react` and `fire` return effects and never perform them.
  Effects are plain data and hold no functions.
- Time comes only from the backend's clock.
- Every input and output goes through the one backend port.
- Nothing in `src/` sleeps or reads a wall clock, and nothing spawns a
  process per unit of work but one: an outside call's performer runs in a
  process of its own, which the copy that performs the call waits on for
  at most the call's patience, so that application code that hangs or
  dies never stops the copy. Work is offered (`pending`) and performed
  (`perform`) one step at a time, the calls among it one after another;
  loops and the simulation are drivers over those two.
- Errors and reasons are types. Free text appears only as a detail inside a
  typed variant.

## The parts an author meets

| Part       | What it is                                                                                      | Module            |
| ---------- | ----------------------------------------------------------------------------------------------- | ----------------- |
| definition | one builder: a state machine's name, storage and `evolve`, then what it accepts, hears and arms | `shire`           |
| contract   | what a state machine accepts, answers and announces, with codecs                                | `shire/contract`  |
| `Storage`  | `load` and `save` on the author's own tables, or a document                                     | `shire/storage`   |
| system     | state machines started on a backend, stepped, and their parked work                             | `shire/system`    |
| backend    | where turns, the outbox and timers live: memory, or a package                                   | `shire/memory`, … |
| workflow   | rules whose runs wait on deadlines or rest, lifted onto the builder                             | `shire/workflow`  |

`shire` holds only what state machines are defined with and imports nothing
that runs. `shire/system` holds running.

A **state machine** is one state type and one partition key, defined with
`shire.state_machine` and run in a system; the word means that and nothing
else. The owner of a business area, a context, may hold several state machines,
each with its own state and key (orders keyed by order, invoices keyed by
invoice). The library builds and runs state machines and has no notion of the
context that owns them.

## 1. The rules

```gleam
pub type Decision(change, timer, refusal) {
  /// Applied, and answered in this turn.
  Accept(changes: List(change), effects: List(Effect(timer)))
  /// Applied, and its answer owed: a later turn settles it.
  Owe(changes: List(change), effects: List(Effect(timer)))
  Refuse(refusal)
}

pub type Reaction(change, timer) {
  /// Taken: applied and performed in one commit.
  Reaction(changes: List(change), effects: List(Effect(timer)))
  /// Not taken: set aside for a person, because the state machine cannot take
  /// it.
  SetAside(because: String)
}

pub opaque type Effect(timer)

pub fn announce(topic: Topic(fact), fact: fact) -> Effect(timer)
pub fn tell(to: Inbox(other, answer, refusal), command: other) -> Effect(timer)
pub fn ask(to: Inbox(other, answer, refusal), command: other) -> Effect(timer)
pub fn call(outside: Outside(input, output, failure), input: input) -> Effect(timer)
/// Arm `timer` in this partition to fire at `at`.
pub fn arm(at: Timestamp, timer: timer) -> Effect(timer)
pub fn disarm(timer: timer) -> Effect(timer)
/// Answer, now, the earliest answer this partition owes to a command
/// equal to `command`, with what the state machine answers (section 4).
pub fn settle(own: Inbox(command, answer, refusal), command: command) -> Effect(timer)
/// Answer, now, every answer this partition owes.
pub fn settle_all() -> Effect(timer)
```

A state machine's rules are three kinds of pure function, one per kind of
input, and `evolve`, which applies one change to a state: `decide` takes
a command, `react` takes what the state machine heard, and `fire` takes one of
its timers come due. Each is given the state and the time of its turn.

- **Three kinds of input, each its own type.** A **command** is public:
  it is what an inbox carries, it has a codec, it comes from a caller, a
  tell or an ask, and `decide` may refuse it. What a state machine **hears**
  (a fact announced, the answer to an ask it made, the result of a call
  it made) and its **timers** are its own. Nobody is owed a refusal of
  either, so `react` and `fire` cannot refuse; but a state machine may be
  unable to take one, a fact that contradicts its state, and then it is
  set aside for a person (`SetAside`, with the reason). No inbox carries
  what a state machine hears or its timers, so there is no way to write a send,
  a tell or an ask of one: `send`, `tell` and `ask` take the inbox's
  command type only.
- **Only a timer is written.** What is heard is made, on delivery, from
  the line it arrives on, and taken in that turn: it is never stored, so
  it has no codec. A timer waits in a row until it comes due, so its type
  has the one codec a state machine declares for it (section 4). `Effect(timer)`
  carries the timer type, so a decision can arm only a timer of the type
  its state machine declared, and a state machine that declared none (`NoTimer`,
  a type with no value) cannot arm one.
- **The time of the turn** is an input of every decision. It is read once
  per turn from the backend's clock and recorded with the turn, so a
  command sent again answers from its record and is never decided again
  at another time. `decide`, `react` and `fire` stay pure: a decision is a value
  of its inputs, the time included.
- **An answer may be owed.** `decide` accepts a command and answers it in
  its turn (`Accept`), or accepts it and owes its answer (`Owe`): the
  changes and effects are written in this turn, and the answer in a later
  one, a `decide`, a `react` or a `fire` of the same partition whose
  effects settle it. Nothing is handed to the decision for it: the
  command it decides is the name of the answer it owes, as a timer's
  value is its name. The state keeps whatever the state machine needs to settle
  it later, usually the command or what rebuilds it, with its own storage; the
  library keeps the asker.
- `settle(own, command)` answers the earliest answer the partition owes
  to a command equal to `command` (compared as values with `==`, as
  timers are); `settle_all()` answers every one. Equal commands from two
  askers are two answers owed, settled one at a time in the order they
  were owed, as each was decided on its own. A settle with nothing owed
  to settle does nothing: a decision cannot know whether its command was
  owed to anyone (below), so the state machine that owes cannot know it either.
  Within a turn, the answer its own decision owes is owed before its
  effects settle, so `Owe` with a `settle` of its own command answers
  at once, unless an earlier equal command was owed first.
- There is no answer value in any effect. An answer is declared once per
  state machine (section 4), a pure function of the command, the state and the
  changes of the turn that writes it, whether that is the command's own
  turn or a later one. So `decide` behaves the same however its command
  arrived, and an answer settled later cannot have the wrong type.
- Whether an answer is owed to anyone follows from how the command
  arrived, as whether a refusal is: owed to a direct caller and to an
  asker; to nobody for a tell. A told command a decision owes is applied
  and owes nothing: there is nobody to answer, and nothing is listed as
  owed.
- A timer is identified by its value: two equal timers are one timer,
  whatever text their codec writes. Arming an equal timer again replaces
  its due instant; `disarm` names the timer. There are no timer keys an
  author writes. A timer fires in the partition that armed it,
  so a timer of another partition cannot be written.
- A timer is a wake-up, not a rule: a decision sees the time, so a rule
  that refuses a late command compares instants, whether or not a timer
  has fired.
- A state machine that must wait for something records that in its state; no
  decision puts its input off.
- Two equal effects compare equal with `==`, so rules are tested by
  comparing `Decision` and `Reaction` values, with no backend. A decision
  that owes is tested the same way: `Owe` holds no function and no token.

## 2. The contract

```gleam
pub opaque type Name
pub opaque type Partition
pub opaque type Id                              // a caller's id for one command
pub type Codec(a) { Codec(encode: fn(a) -> String, decode: fn(String) -> Result(a, DecodeError)) }

/// What a state machine accepts, what it answers an accepted command with, and
/// what it refuses with.
pub opaque type Inbox(command, answer, refusal)
pub fn inbox(of: Name, commands: Codec(command), key: fn(command) -> Partition)
  -> Inbox(command, Nil, Nil)
pub fn answering(inbox: Inbox(command, Nil, refusal), with: Codec(answer)) -> Inbox(command, answer, refusal)
pub fn refusing(inbox: Inbox(command, answer, Nil), with: Codec(refusal)) -> Inbox(command, answer, refusal)

/// What an asker hears back, and a caller of an outside.
pub type Reply(answer, refusal) {
  Answered(answer)  Refused(refusal)  PassedOver(by: String, because: String)
}

pub opaque type Topic(fact)
pub fn topic(of: Name, kind: String, codec: Codec(fact)) -> Topic(fact)

/// A place in the order a state machine's lines were committed: where a read
/// of one of its topics resumes. Written as text to be kept.
pub opaque type Position
pub fn beginning() -> Position
pub fn position_text(position: Position) -> String
pub fn position_from_text(text: String) -> Result(Position, Nil)

/// A fact and its envelope: the partition that announced it, the time of
/// the turn that announced it, and its position.
pub type Envelope(fact) {
  Envelope(fact: fact, from: Partition, at: Timestamp, position: Position)
}

pub opaque type Outside(input, output, failure)
pub fn outside(called: String, input: Codec(input), output: Codec(output),
  patience: Duration) -> Outside(input, output, Nil)
pub fn failing(outside: Outside(input, output, Nil), with: Codec(failure))
  -> Outside(input, output, failure)
/// Why a call did not come to its output.
pub type NotDone(failure) {
  /// Certainly not performed, for the reason the outside declares.
  Failed(failure)
  /// Not known whether it was performed.
  Uncertain(reason: String)
}
/// Nothing, written as nothing: the codec of a type with one value.
pub fn nothing() -> Codec(Nil)

// The codecs a contract holds are public reads.
pub fn inbox_commands(inbox) -> Codec(command)
pub fn inbox_answers(inbox) -> Codec(answer)
pub fn inbox_refusals(inbox) -> Codec(refusal)
pub fn topic_codec(topic) -> Codec(fact)
pub fn outside_input(outside) -> Codec(input)
pub fn outside_output(outside) -> Codec(output)
pub fn outside_failures(outside) -> Codec(failure)
```

- A command names its own partition through its inbox: it cannot be sent
  to the wrong one. What a state machine hears and its timers name none: each
  runs in the partition that armed it, asked or called, or that its
  hearing of a fact names.
- What a state machine hears and its timers are not part of any contract: no
  inbox carries one. Only a timer is ever written as text, with the codec
  of timers its state machine declares (section 4).
- A contract has no version. An inbox has one command type and a topic
  one fact type; an inbox is addressed by its state machine's name, a topic by
  its owner and kind, and that is all a line, an edge or a hearing names
  of them.
- The inbox carries the answer and refusal codecs, so an asker cannot pair
  an inbox with the wrong answer type. An inbox answers and refuses with
  `Nil` until `answering` and `refusing` give it codecs: a state machine nobody
  asks writes no codec it never uses.
- A fact's line is in the outbox of the partition that announced it; that
  is the partition it comes from. A fact travels in its envelope: that
  partition, the time of the turn that announced it, and its position. A
  fact names no reader: whoever hears it reads the envelope, so a fact
  carries no subscriber's routing key, and a projection knows how old
  what it heard is.
- A position orders the lines of one state machine as they were committed. It
  is the same order the relay reads them in: a position read once is
  never overtaken by a line committed later.
- An id a caller gives and an id the library derives for a delivery, a
  timer or a call are different constructors of `Id`: they cannot
  collide. A call's id names its line, so `complete` needs nothing else
  to find it.
- A call comes to one of three outcomes: done, with its output; failed,
  certainly not performed, with a reason of the type the outside declares
  (`failing`, as an inbox declares its refusals; `Nil` until then); or
  uncertain. Its result is heard as a `Reply(output, NotDone(failure))`:
  the output `Answered`, a failure or an uncertainty `Refused`, and a
  person's skip of the call `PassedOver`, as for an ask. A call is
  uncertain when the outside says so, when what performs it crashes or
  outlasts its patience, or when its patience lapses with no result
  stored. Only the outside can say failed: the library never knows that
  a call was not performed.
- An outside declares its patience: how long one call of it may take,
  from the moment it is begun until its result is stored, whether the
  performer gives it at once or it is completed later. It has no default.
  It is the lease of a call (section 5): no copy takes a call another
  began until its patience lapsed.

**Formats change readers first.** A codec owns compatibility: it reads
every format its type was ever written in and writes the latest. Every
copy that may read a text runs a codec that reads a new format before any
copy writes it, so no copy meets a body it cannot read and nothing is
drained. A copy that does meet one answers `NotWritten(Undecodable)` and
writes nothing.

**Identity is the value, not its text.** An id's record keeps its command
as written, and a turn reads it back with the codec of the day and
compares it with `==`: the same value is the same command, whatever
format wrote it. A turn that arms or disarms reads its partition's armed
timers back the same way, with the codec of timers, so a timer armed in
an older format is an equal timer now. A codec may therefore write an existing
value anew.

**What no longer reads is set aside, and holds back only what needs it.**
A stored text that a turn needs and cannot read with the codec of the day
makes that turn write nothing and answer `NotWritten(Undecodable)`, as any
body does; as work, it is tried again and parked at `max_attempts`, for a
person to retry once a codec reads it, or to skip. Work that does not need
the text runs. A partition's state is needed by every turn that runs its
rules; a line's body by its delivery,
which holds back the later lines of its place for its reader alone; a
recorded command by a repeat of its id; an answer owed by a turn that
settles (a workflow's move to rest settles them all); a call's input by
the call alone. A timer's row is needed by its own firing, which parks,
and by a turn that may name it. An arming or a disarming names a timer by
its value, which any armed row that does not read may be, so it writes
nothing until a person skips that row's firing or a codec reads it. A
workflow's move needs no row's value to keep its timers or to rest; a wait
disarms such a row by its key, as a timer it does not name, and arms the
deadline it may have been anew, so that deadline fires once; but a wait
that arms a deadline at the instant of such a row that fired writes
nothing, since that row may be the same deadline, spent, which never fires
again. `system.read` of a partition whose armed row does not read is
`Unreadable`.

## 3. Storage

```gleam
pub type Storage(state, command, change) {
  Storage(
    runs_on: String,
    load: fn(Turn, Need(command)) -> Result(state, LoadError),
    save: fn(Turn, Changed(state, change)) -> Result(Nil, SaveError),
  )
}
/// What a turn decided: `changes` from `before`, leading to `after`.
pub type Changed(state, change) { Changed(before: state, changes: List(change), after: state) }
pub type Need(command) { For(command)  Whole }
pub opaque type Turn
pub fn partition(turn: Turn) -> Partition

/// A partition's whole state as one document, the text `codec` writes, on
/// any backend; a partition with no document is in the state `initial`
/// names for it.
pub fn document(codec: Codec(state), initial: fn(Partition) -> state)
  -> Storage(state, command, change)
/// The storage of a state machine that keeps no state: each turn's changes
/// written by `write`, nothing loaded.
pub fn writes(runs_on: String, write: fn(Turn, List(change)) -> Result(Nil, SaveError))
  -> Storage(Nil, command, change)
/// The `runs_on` of a storage that runs on any backend.
pub const any_backend = "any"
```

A command's turn loads `For(command)`; a turn of something heard or of a
timer, like a query, loads the whole partition (`Whole`).

`load` of a partition that holds nothing returns the initial state: the
storage owns it, and nothing else is given one. A state is born knowing
its partition: every storage's initial state is a function of the
partition (`fn(Partition) -> state`), so a state that names its own
partition needs no command to learn it. A storage holds no rules:
`save` is given the state the changes lead to, folded once with the
state machine's own `evolve`, so no second set of rules can disagree with it.
`storage.document(codec:, initial:)` keeps a partition's whole state as
one document of text, written with its codec, on whichever backend the
system starts on: every backend keeps one document per partition through
its port (`backend.Backend.document`), in the turn's own transaction, so
the state always passes through its codec, on memory as on a database.
A turn that changes nothing writes no document. `shire/memory.storage(initial)`
holds states as values in the memory backend, under the state machine's name
and the partition; a database backend's storages keep them in the
state machine's tables, the author's own through the backend's connection.
Either way the state is the backend's: a plan built again, with its
storage made anew, reads what its state machines left there. A storage runs on
one kind of backend (`runs_on`), or on any (`any_backend`); a system on
another kind does not start. `storage.writes` is the storage of a state machine
that keeps no state of its own, a projection that writes each turn's
changes where they belong, with `shire.keeps_nothing` for its `evolve`.

What a storage writes through the backend's connection commits with the
turn, so a storage may also write a table of an application's own: that
is how a table existing code reads is kept beside a state machine without
a second writer ([adopting.md](adopting.md)).

`shire/testing.storage_conforms(storage:, decide:, evolve:, initial:,
commands:, on:, state machine:, partition:) -> Result(Nil, Mismatch)` checks an
author's storage against its rules on a real backend, at the backend's time. After each command, a
`Whole` load must equal the fold of `evolve`. A `For(command)` load may
hold less than the whole state, so it is checked by what it makes the
rules decide: the decision must be the one the whole state gives.

## 4. A state machine

```gleam
/// A state machine as it is being defined. `declared` is what it declared:
/// `Declared(command, timer)`, `NoCommand` and `NoTimer` until it does.
pub opaque type Definition(state, change, command, timer, answer, refusal, declared)
/// A complete definition: what `system.add` takes.
pub type Defined(state, change, command, timer, answer, refusal) =
  Definition(state, change, command, timer, answer, refusal, Declared(command, timer))
pub type Declared(command, timer)
/// The command type of a state machine that accepts nothing: a type with no
/// value.
pub type NoCommand
/// The timer type of a state machine that arms nothing: a type with no value.
pub type NoTimer

pub fn state_machine(named: Name, storage: Storage(state, command, change),
  evolve: fn(state, change) -> state)
  -> Definition(state, change, command, timer, Nil, Nil, Declared(NoCommand, NoTimer))
/// At most once, and before declaring timers or not: one inbox.
pub fn accepts(Definition(.., Nil, Nil, Declared(NoCommand, t)),
  inbox: Inbox(command, Nil, refusal),
  decide: fn(state, Timestamp, command) -> Decision(change, timer, refusal))
  -> Definition(.., Nil, refusal, Declared(command, t))
pub fn accepts_answering(Definition(.., Nil, Nil, Declared(NoCommand, t)),
  inbox: Inbox(command, answer, refusal),
  decide: fn(state, Timestamp, command) -> Decision(change, timer, refusal),
  answer: fn(command, state, List(change)) -> answer)
  -> Definition(.., answer, refusal, Declared(command, t))
/// Any number of times, each with its own type of what is heard.
pub fn hears(Definition(.., declared), hearings: List(Hearing(heard)),
  react: fn(state, Timestamp, heard) -> Reaction(change, timer))
  -> Definition(.., declared)
/// At most once.
pub fn timers(Definition(.., Declared(c, NoTimer)), codec: Codec(timer),
  fire: fn(state, Timestamp, timer) -> Reaction(change, timer))
  -> Definition(.., Declared(c, timer))
pub fn plain(decide: fn(state, command) -> Result(List(change), refusal))
  -> fn(state, Timestamp, command) -> Decision(change, timer, refusal)
pub fn keeps_nothing(state: Nil, change: change) -> Nil

/// Where an edge starts reading its topic: from its first fact, or from
/// the moment the edge is first started.
pub type Start { FromBeginning  FromNow }
/// What a fact makes heard, each with the partition it runs in: none (the
/// fact is ignored, its line settles with no turn), one, or several, at
/// most one per partition.
pub fn on_fact(topic: Topic(fact), from: Start,
  as_heard: fn(Envelope(fact)) -> List(#(Partition, heard))) -> Hearing(heard)
/// The answer to something this state machine asked: what it asked, and what
/// came back. It runs in the partition that asked.
pub fn on_answer(
  to: Inbox(other, answer, refusal),
  as_heard: fn(other, Reply(answer, refusal)) -> heard,
) -> Hearing(heard)
/// The result of a call of `outside`, heard as an answer is.
pub fn on_result(
  outside: Outside(input, output, failure),
  as_heard: fn(input, Reply(output, NotDone(failure))) -> heard,
) -> Hearing(heard)
```

- **One builder, capabilities added when used.** `state_machine` starts a
  definition that accepts nothing, hears nothing and arms nothing; each
  capability is added by the function that declares it, with the one
  function it needs, in any order. Nothing is declared that is not used:
  there is no placeholder reaction, answer or codec.
- **What was declared is in the type.** A definition's last type
  parameter records the command type it accepts and the timer type it
  arms. `system.add` takes only a `Defined`, whose declared types are the
  ones its rules use: a state machine whose rules arm a timer but that declared
  no timers, or whose storage names a command it does not accept, does
  not compile. `accepts` and `timers` each take a definition that has
  not declared them yet, so neither can be declared twice.
- **A state machine that accepts nothing** (it only listens) has the command
  type `NoCommand`, which has no value, and no `Inbox` names it: `tell` and
  `ask` take an inbox, so neither can be written to it, and `send` takes a
  command, of which it has none. A tell or an ask of an inbox built with its
  name is addressed to an inbox the system does not have (section 5).
- **A state machine that arms nothing** has the timer type `NoTimer`, which has
  no value: it writes no codec of timers, and `arm` cannot be written in
  its rules.
- **The name and the inbox.** The inbox owns a state machine's name, since
  the inbox is what senders import: a definition that accepts one states
  the name once by reading it there (`named: contract.inbox_name(inbox)`).
  That is a convention, not a check of the types: a definition may still
  name itself, and a system whose state machine's inbox carries another
  name does not start (`InboxOfAnotherName`). A state machine with no
  inbox names itself, or, if it announces, takes the name of its topic
  (`contract.topic_name`).
- **Helpers on the builder.** `shire.plain(decide)` lifts rules that
  need neither the time nor any effect, `fn(state, command) ->
Result(List(change), refusal)`, to a `decide`: accepted, a command is
  answered in its turn. `shire.keeps_nothing` is the `evolve` of a
  state machine that keeps no state (`storage.writes`). There is no second
  entry point: a helper fills one argument of the builder.
- **Several groups of hearings.** `hears` may be given several times,
  each group with its own type of what is heard and its own `react`. The
  groups together are one state machine's hearings: a topic, an inbox or an
  outside heard in two of them is heard twice, which does not start
  (`HeardTwice`).
- `timers` gives the one codec of the state machine's timers. Only a timer is
  written with it; the library writes nothing else a state machine hears as
  text.
- `answer` is a pure function of an accepted command, and of the state
  and the changes of the turn that answers it: the command's own turn
  (`Accept`), or the later turn that settles it (`Owe`, then `settle`).
  It is recorded, encoded, with the command, so the sender hears it in
  `Applied` and a repeat of the id hears the same; an asker hears the
  same answer as `Answered`. A refusal reaches the asker as the same
  typed refusal a direct caller gets, and is always written in the
  command's own turn: a later turn answers, it never refuses. A "no"
  that comes later is a value of the answer type. `accepts` declares an
  inbox that answers nothing (`Nil`). What is heard and a timer answer
  nothing.
- The library keeps what is owed, in the partition that owes it: the
  command as its codec wrote it, who is owed (the caller's id, or the ask
  and its root), and since when. A settling turn reads the partition's
  answers owed back with the codec of the day and compares them with
  `==`, as it reads armed timers. One it cannot read answers
  `NotWritten(Undecodable)` and writes nothing.
- A settled answer is computed from the state as the owed command needs
  it: the settling turn loads the partition for the owed command
  (`For(command)`) after its own changes are saved, and gives `answer`
  that state, never what the settling command loaded. With a storage
  that loads the whole state for every need, as both built-in ones do,
  that load is the state the turn just saved.
- The answer line a later turn writes for an asker carries the ask's
  root and the ask's depth plus one, as if the ask had been answered in
  its own turn, not the settling turn's depth plus one: the answer
  belongs to the asker's chain, and a chain that settles another's
  answer must not deepen it, nor make it look shallower than it is.
- What a partition owes is listed with how long it has been owed
  (`system.owed`, and the report's `owed`). A workflow owes for every
  command it answers at rest while it waits, so an owed answer alone is
  normal; the check that means
  something is age: an answer owed past every deadline and patience the
  owing state machine declares is stuck, since a waiting run always has a
  deadline armed and settles when it next rests. The snapshot read of a
  partition shows what it owes beside its armed timers.
- An `on_fact` function sees the fact in its envelope and makes a list of
  values heard, each in its partition. An empty list ignores the fact:
  the line settles with no turn and nothing recorded, and the
  reconciliation counts it as delivered. Each value of the list runs in a
  turn of its
  own partition, under an id derived from the line, the reader and that
  partition, so each is applied once however often the line is
  delivered; the reader's place passes the line in the commit of the
  last. The function must say the same of the same fact every time; a
  list that names one partition twice is a defect of the rules, as a
  crash is.
- Every hearing of a topic declares where it starts: `FromBeginning`
  reads every fact the topic has, `FromNow` only those committed after
  the edge was first started. There is no default. The start of an edge
  from now is fixed, in the hearing state machine's store, by the first start
  that meets it; a later start, of any copy, keeps it. It is the point of the
  topic's order before which every line is already safe to read: no fact
  committed after that start is missed, and a fact whose commit was in flight as
  it started may be read.
- A turn that asks an inbox, or calls an outside, for which the state machine
  declared no hearing is a defect of the rules: nothing is written.
- Fact edges are derived from `on_fact` hearings. There is no second
  declaration to disagree with them; `system.edges` returns the graph.
- **Deadlines are their owner's.** A state machine never times out on another
  state machine's silence: the state machine that owns a deadline arms it, and
  announces its lapse as a fact; whoever waits on it hears that fact.

```gleam
pub type Answer(answer, refusal) {
  Applied(answer)
  /// Applied: its changes and effects are written, and its answer is owed.
  /// Send the same id again to hear it once a later turn settled it.
  Owed
  Refused(refusal)
  /// This id was used before for other content.
  Conflict
  /// Certain: nothing was written. Try again later with the same id.
  NotWritten(why: NotWritten)
  /// Not known: it may have been saved. Ask again with the same id.
  Unknown(why: Unknown)
}
pub type NotWritten { Busy  Unavailable  Crashed(reason: String)  Undecodable(reason: String) }
pub type Unknown { CommitUnanswered(detail: String) }
```

One answer type, whoever asked. A direct caller whose command is owed
hears `Owed`; the same id sent again hears `Owed` until a later turn
settles it, then `Applied(answer)`, the same from then on. No call
blocks or waits for the answer, and the library notifies nobody: the
caller sends again. An asker
hears nothing until the answer is settled, then hears it as `Answered`,
as if it had come at once. A refusal is a command's only: whether it
is an outcome follows from how the command arrived. From a direct caller
or an ask, it is owed, recorded and sent; from a tell, nobody is owed it,
nothing is written, and the tell is parked for a person, who retries it
against the state it then finds, or skips it. What is heard and a timer
are never refused: the turn applies what `react` or `fire` takes, or,
set aside, writes nothing and is
parked at once for a person, who retries it against the state it then
finds, or skips it, as a told command refused. If the rules, the storage
or a codec crash, or a body does not decode, a turn writes nothing and is
tried again and parked as any work is (section 5). A result is stored before it is
delivered (section 5), so a retry delivers the same result again: it never
performs the call again.

## 5. A system

```gleam
// shire/system
/// A plan whose direct commands are sent with an origin written with `origins`.
pub fn plan(origins: Codec(origin)) -> Plan(origin)
pub fn add(plan: Plan(o), definition: Definition(s, c, sg, a, r)) -> #(Plan(o), Handle(s, c, sg, a, r))
/// Who performs an outside call, at most once per call, with the call's
/// own id.
pub fn performs(plan: Plan(o), outside: Outside(input, output, failure),
  with: fn(Id, input) -> Performed(output, failure)) -> Plan(o)
pub type Performed(output, failure) {
  /// Finished now: done, or not done.
  Finished(Result(output, NotDone(failure)))
  /// Taken, not finished: completed later by `complete`, within patience.
  Taken
}
/// Complete, from outside any turn, a call its performer took: its result
/// stored as the call's, unless another result was stored first.
pub fn complete(system: System(o), outside: Outside(input, output, failure),
  call: Id, came: Result(output, NotDone(failure))) -> Completion
pub type Completion {
  /// This result is the call's: stored now, or before by the same.
  Completed
  /// Another result was stored first: this one is dropped.
  Superseded
  /// No call of `outside` under this id was begun.
  NoSuchCall
  /// Certain: nothing was stored. Complete again later.
  NotStored(why: NotWritten)
  /// Not known whether it was stored. Complete again with the same.
  Unsure(why: Unknown)
}
pub fn edges(plan: Plan(o)) -> List(Edge)
pub fn start(plan: Plan(o), on: Backend) -> Result(System(o), List(Problem))
pub fn start_with(plan: Plan(o), on: Backend, options: Options) -> Result(System(o), List(Problem))
pub fn get(system: System(o), handle: Handle(s, c, t, a, r)) -> Result(StateMachine(s, c, t, a, r, o), GetError)

/// A command, never what is heard or a timer: no function sends one.
pub fn send(state_machine: StateMachine(s, command, t, answer, refusal, origin), id: Id, origin: origin,
  command: command) -> Answer(answer, refusal)
/// A partition as committed, all of one moment: its state, the timers that
/// will fire in it, how many turns committed in it, and what it owes.
pub fn read(state_machine: StateMachine(state, c, timer, a, r, o), partition: Partition)
  -> Result(Snapshot(state, timer), LoadError)
pub type Snapshot(state, timer) {
  Snapshot(state: state, armed: List(Armed(timer)), turns: Int, owed: List(OwedAnswer))
}
pub type Armed(timer) { Armed(timer: timer, due: Timestamp) }
/// The facts of a topic past a position, in their envelopes, at most
/// `at_most` of them, and the position the next read starts from.
pub fn facts(system: System(o), topic: Topic(fact), after: Position, at_most: Int)
  -> Result(Page(fact), FactsError)
pub type Page(fact) { Page(facts: List(Envelope(fact)), next: Position) }
pub type FactsError {
  OwnerNotInSystem(owner: Name)  FactsUnread(StoreError)
  FactUndecodable(position: Position, reason: String)
}
/// The direct command at the root of a record, a line or a timer, and its origin.
pub fn root(system: System(origin), of: Traced) -> Result(Rooted(origin), RootError)

/// At most `at_most` pieces of work offered to this copy, claimed for it.
pub fn pending(system: System(o), at_most at_most: Int) -> Result(List(Work), StoreError)
pub fn perform(system: System(o), work: Work) -> Done
pub fn settle(system: System(o)) -> Result(Int, StoreError)
/// Let go of every claim this copy holds, but a call it began.
pub fn release(system: System(o)) -> Result(Nil, StoreError)
/// The time now by the backend's clock.
pub fn now(system: System(o)) -> Timestamp
/// When the earliest thing not yet offered falls due: a timer, a pause, a
/// lease another copy holds. `None`: nothing waits on the clock.
pub fn next_wake(system: System(o)) -> Result(Option(Timestamp), StoreError)

/// Lag per reader and source, the counts of work tried again and parked,
/// and the lines the backend holds back from every reader: read from
/// indexes, never a scan of the store.
pub fn watch(system: System(o)) -> Result(Watch, StoreError)
pub fn parked(system: System(o)) -> Result(List(ParkedWork(String)), StoreError)
/// Every answer owed, with who is owed it and since when: read from an
/// index, never a scan of the store.
pub fn owed(system: System(o)) -> Result(List(OwedAnswer), StoreError)
/// The work parked in one state machine, its refusal as the state machine's own
/// type.
pub fn parked_in(state_machine: StateMachine(s, c, sg, a, refusal, o)) -> Result(List(ParkedWork(refusal)), LoadError)
pub fn skipped(system: System(o)) -> Result(List(SkippedWork), StoreError)
pub fn unrouted(system: System(o)) -> Result(List(Unrouted), StoreError)
pub fn retry(system: System(o), work: Work) -> Result(Nil, AsideError)
pub fn skip(system: System(o), work: Work, by: String, because: String) -> Result(Nil, AsideError)

pub fn view(of: StateMachine(state, c, sg, a, r, o), by: fn(StateMachine(..), Partition) -> Result(x, LoadError))
  -> View(List(#(Partition, x)))
pub fn reconcile(system: System(o), grace: Duration, invariants: List(Invariant)) -> Result(Report, StoreError)

pub type OwedAnswer {
  OwedAnswer(state_machine: Name, partition: Partition, id: Id,
    /// The ask owed the answer; `None`: a direct caller, under `id`.
    asked: Option(LineId), since: Timestamp, age: Duration)
}
```

`work.Work` has three kinds: `Deliver` a line to its reader, `Fire` a
timer, and `Call(line: LineId)`, perform the call written as `line`, by
the state machine that made it. Of `Done`, `CallTaken` says the performer took
the call and will not give its result now, and `Dropped` carries the
performance's `Result(String, NotDone(String))`. (`Taken` and `Dropped`
name the performer's and the performance's outcomes, so the completion's
own "dropped" is `Superseded`: one module cannot name two constructors
alike.)

`Options` are `max_attempts`, `pause`, `longest_pause`, `claim` (how
long a copy holds work it was offered), `deepest` (the greatest depth of
a message, below) and `observe`, a function given each `Event` as it
happens:

```gleam
pub type Event {
  /// A direct command's turn: how long it took, and its answer.
  Sent(state_machine: Name, partition: Partition, took: Duration, answer: Answer(Nil, String))
  /// A piece of work performed: how long it took, and what became of it,
  /// parked included.
  Performed(work: Work, took: Duration, done: Done)
}
```

`observe` is for telemetry only. It is given values, never a handle on
the store; it is called after what it reports is over, and a crash in it
is dropped, so it cannot change a turn. It must return at once. Its
durations are read on the backend's clock. What must be observed
reliably is announced as a fact and read by position (`facts`); there is
no notice of a commit and no publish and subscribe of the library's own.
A start reports
every `Problem` at once: two state machines with one name, a
hearing for a state machine that is not there, one thing heard twice, an outside
nobody performs or performed twice, an outside whose patience is not
longer than zero, a storage built for another kind of
backend, tables not installed, a store that does not answer (also while
the database drops connections: a start returns its problems, it never
crashes), options that make no sense. Every call a started system makes on
its backend is guarded the same way: a store client that crashes is a
store that does not answer (a `StoreError`, or for a turn an outcome not
known), never a crash of the caller or of its driver.

- **Origins.** Every direct command is sent with a typed origin (who sent
  it and why), declared once per system with its codec. The origin is
  recorded with the command's record in the same commit. Every record of
  a delivery or a firing, every line and every arming names the direct
  command it came of (its root); `root` answers, for any of them, which
  direct command, by whom and why, is at the root. Deliveries and firings
  carry no origin of their own. Sending an id again
  answers from its record, whatever origin the repeat carries. A turn of
  something heard or of a timer runs under an id derived from the work it runs for: found recorded
  by a turn of what it came of, it is done; found recorded by a direct
  command, the id was taken by other content, a `Conflict`.
- **Time.** A turn reads the backend's clock once, before it decides:
  that instant is what its guard is checked at (a timer due, a line
  offered) and what `decide`, `react` or `fire` is given, and it is recorded with
  the turn's record. A command sent again answers from its record and
  runs nothing, so it is never decided at another time. Should the clock
  step back, a claim or a pause taken before the step lasts its length
  plus the step, nothing fires early or twice, and an age read
  (`owed`, `watch`) is no time rather than below it.
- **Addressing.** A turn tells or asks only an inbox the system has:
  otherwise the sender's turn is `Crashed`, naming the target, and writes
  nothing. A state machine that accepts nothing has no inbox. A line is unrouted
  only when the system starts again without its reader.
- **Reading.** `read` reads a partition's state, its armed timers, its
  count of turns and the answers it owes in one transaction of one moment,
  so the state and the timers never disagree, and of two reads the one with more turns is the
  newer. A partition no turn wrote reads as the storage's initial state,
  nothing armed, no turns, nothing owed.
- **Facts by position.** `facts` reads a topic as the relay does, the
  same read: the lines of the topic's owner past a position, in commit
  order, of the topic's kind, each read with the topic's codec into its
  envelope. A page ends at `at_most` facts, or where no line is yet safe
  to read; `next` is past every line the read passed, read or not, so
  paging from it misses nothing and repeats nothing. A fact that does not
  decode is an error naming its position. A partner's feed, a screen
  that follows a partition, a projection outside the system: each is
  this read, kept at its own position.
- **Depth.** Every record, line and timer stands in a chain
  (`work.Chain`): the direct command at its root, and its depth. A chain
  is what follows from one arrival from outside the system: a direct
  command, a person's action, the clock, or the result of an outside
  call. A direct command begins its own chain at depth zero; any other
  turn's record stands in the chain of the input it handled, and the
  turn's lines are one turn down from it (`work.next`). The backend
  derives each line's and each arming's chain from the record it commits
  under, so a turn never names a depth. The answer a person's skip
  writes is at depth zero. The turn that stores a call's result begins a
  new chain at the call's root (`backend.result_chain`), however the
  result came: performed, uncertain once its patience lapsed, or
  completed later through `system.complete`; the call's answer is one
  turn down, and what the turn that hears it makes two. An ask's answer, by
  contrast, is one deeper than the ask. A line past the system's `deepest` is not
  delivered, and a timer past it does not fire: it parks at once for a
  person, its reason `TooDeep` with its depth. A
  person skips it, which ends the chain; a retry checks it again against
  the `deepest` of the system that retries it, so a chain that is long by
  design is let through by declaring a greater depth. Conversation
  between state machines, an ask and its answer, a tell back, is ordinary: it
  is bounded by its length, not by its shape, so no graph of the plan is
  checked.
- **A timer starts a new chain** when it is due later than the turn that
  armed it, and continues its chain (the arming turn's depth, plus one)
  when it is due at or before that turn's time. A chain that waits for
  the clock at every step is a schedule, as rules that arm their next
  reminder is, and the clock bounds it: each step waits for its instant.
  A chain that does not wait is bounded by depth, through timers as
  through messages.
- **A call's result starts a new chain**, so a workflow that makes
  outside calls in sequence runs as long as it needs, however many calls
  it makes. A loop between state machines that passes through an outside call
  is therefore not bounded by depth: each round costs a real call,
  performed at most once and paced by its outside's patience, and only
  the rules end it. A loop of asks, answers and tells alone stays bounded
  by depth.

- A state machine reads each source partition's lines in order: the facts it
  hears and the lines addressed to it (tells, asks, answers). Each
  reading state machine keeps its own place per source partition, so parked
  work holds back only the later lines of that partition for that
  reader. A hearing reads a topic from where its edge starts. Order is kept among
  messages to one state machine, not among calls to the world: a state machine's
  own calls are not read through a place (below), so a slow, taken or parked
  call holds back nothing. A run that needs one call's result before the next
  call waits for the result.
- Finding work costs what is found. A state machine's calls are found as its
  timers are, by an index of its call rows that are offered, and add
  nothing to the walk. Each reader keeps, per source, a mark
  in the source's commit order; `pending` walks only the lines past it,
  notes on the reader's places which partitions are behind, and offers
  places behind, timers due, and nothing else. A caught-up reader costs
  one indexed read per store. A walk never passes a line whose
  transaction may still commit before it. The mark is a hint: what is
  done is decided by each line's place and the id its delivery runs
  under, so a mark left behind costs only a walk again. It moves only
  forward, and a copy that finds it held by another copy skips writing it:
  no copy waits on a mark.
- `pending` takes at most what it is asked for, fairly: every reader's
  and source's first place, and every state machine's first timer and first
  call, before any one's second, then the longest waiting first. Its
  list comes in one order whatever the backend.
- A delivery's turn commits in the receiver's partition under an id derived
  from the line and the reader, and moves the reader's place in that same
  commit, checked under the partition's lock: a line that is no longer its
  reader's next runs nothing. A line whose turn was recorded before only
  moves the place.
- An ask is answered in the receiver's own commit, or, owed, in the
  commit of the turn that settles it, in the partition the ask
  addressed. Either way the answer is a line of that partition naming
  its ask, and the line names the root of the ask, whatever turn wrote
  it, so `root` of what the asker does with the answer leads to the
  asker's direct command. An answer whose ask the reader never made is
  parked at once. A person's skip of a parked ask answers its asker that
  it was passed over (by whom, why), in the same transaction as the
  skip; the asker hears `PassedOver`. An answer owed is not work: it is
  not parked and has no skip; it is the owing state machine's to settle, and
  the reconciliation lists it (below).
- Settling is checked in the turn: `settle` given another state machine's
  inbox, or a command whose key is another partition, is a defect of the
  rules, and the turn writes nothing. A settled answer is written once:
  a settle finds only answers still owed, under the partition's lock.
- An outside call is an ask whose receiver is the world, performed at
  most once per call id. A call is kept as a timer is: the turn that
  calls writes the call's line and, in the same commit, the call's own
  row, offered at once. It is not read through any place, so each call
  is a piece of work of its own (`Call(line)`), claimed, tried, parked
  and skipped by its row, and a call does not wait behind another. The
  calling state machine reads the call's input first: a copy that cannot read
  it begins nothing, and the call goes by the rule below as any
  unreadable work does, parked on its own row. Then it **begins** the
  call: one write, its own transaction, on the call's row, that marks it
  begun until the outside's patience lapses. Only once that write is known committed is the performer
  invoked, outside any transaction; a write that failed, or whose answer
  was lost, invokes nothing, and the call is left as the store has it.
- The performer runs in a process of its own, and the copy that began
  the call waits on it until the patience lapses by the backend's clock,
  the instant from which another copy may store the call as lapsed.
  Then the process is killed and the call is uncertain; its end is
  awaited before the result is stored, so that, as far as the copies'
  clocks agree, no performer of a call runs once another copy may settle
  it. A crash, an exit, or a linked
  process's death is the call's uncertainty and never ends the copy;
  a copy killed while it waits takes its performer with it. Calls are
  performed one after another, never side by side.
- The performer finishes the call (`Finished`), or takes it (`Taken`):
  the outside has it and will finish it later. A result, given now or
  through `complete` later, is stored as the call's answer, a line of
  the partition that called, in a turn of that partition under the
  call's id that marks the row stored. It then reaches that partition by
  the path an answer takes, and parks, is retried and is skipped as an
  answer is: a retry delivers the stored result, never the call again.
- `complete` is how the outside gives a taken call's result: the call's
  id names it, and nothing else does. It runs a turn of the partition
  that called, guarded by the call's row: begun, and no result stored.
  It is safe to repeat: completing again with an equal result (compared
  as values) answers `Completed` again; with another, or after another
  result was stored first, `Superseded`. It never invokes the performer. A
  person at a decision point is a call completed later: the performer
  shows the call to the person and takes it, and the person's verdict is
  completed.
- A begun call is held by the outside's patience, not by a claim of
  `Options.claim`, and nothing lets it go early. It is offered to no
  copy, the one that began it included, until its patience lapses; then
  to every copy at once, and claimed as any work is. A copy that finds a
  call begun never invokes the performer: if its patience lapsed, it
  stores the result as uncertain; otherwise it does nothing.
- **Uncertainty is the outcome, never a repeat.** A crash of the performer
  (or of the output's codec) stores the result as uncertain at once, with
  the reason; nothing is tried again or parked for it. A call whose
  patience lapses with no result stored, taken or not, is stored as
  uncertain by the copy that takes it then. A crash after the call was
  begun and before the performer was invoked reports uncertain though
  nothing was sent; that is the price of never sending twice. The
  state machine's rules decide what uncertain and failed mean; rules whose
  call is safe to repeat issue a new `call`, a new call with its own id.
  The library never repeats a call.
- **The first result stored stands.** A performer, or a `complete`, that
  answers after another result was stored (its patience lapsed and the
  call was stored uncertain, or a person passed it over) has its answer
  dropped: the perform is `Dropped(came)`, which a driver counts, and
  the completion `Superseded`. What the outside did stands; rules that
  called again on the uncertain result have two calls' worth of effects,
  by their own choice. A result that could not be stored (the store
  failed, its commit lost) is lost: the call is uncertain once its
  patience lapses, unless the commit did write it.
- **A result always arrives.** Once a call's effect committed, the
  calling state machine hears the call's result, its output, its failure or
  uncertain, within the outside's patience after the call was begun,
  plus the time a copy takes to look for work (a driver's
  `longest_sleep`, or less: `next_wake` names the lapse), as long as any
  copy runs. A copy that dies holding a call it has not begun holds it
  for at most one claim first, as for any work.
- A call not done counts as behind in its own state machine's lag, from when
  it was written: a watcher that waits for quiet waits for calls too.
- A person's skip of a parked call writes its result as `PassedOver`, in
  one transaction, as for an ask. A call parks only before it is begun
  (its input unreadable); a begun call never parks.
- A timer instance is its partition, its timer and a generation that
  rises on every arming. Its row is kept under the timer as its codec
  wrote it when it was armed, due at the instant it was armed for;
  arming or disarming a timer reaches every armed row of an equal timer,
  and arms anew under today's text. A firing
  runs only if its instance is still the armed one, checked under the
  partition's lock. The firing's turn spends its instance in its own
  commit, so `armed` lists exactly the timers that will fire: a timer
  whose firing committed is not armed, whatever bookkeeping is still to
  be written.
- One rule decides what becomes of any delivery, timer or call. The
  turn returns its verdict, as it knows how its work arrived: taken, or
  not taken and why.

  | Verdict                                                 | Becomes                                    |
  | ------------------------------------------------------- | ------------------------------------------ |
  | taken: `Applied`, `Owed`, or what is heard or fires     | settled                                    |
  | taken: `Refused` or `Conflict` of an asked command      | settled: the refusal was recorded and sent |
  | not taken: `Refused`, of a told command                 | parked at once; nothing recorded           |
  | not taken: set aside, of what is heard or fires         | parked at once; nothing recorded           |
  | not taken: `Conflict`, of a told command or the rest    | parked at once; nothing recorded           |
  | not taken: past `deepest`                               | parked at once; nothing run                |
  | not taken: `NotWritten(Busy \| Unavailable)`, `Unknown` | tried again after a pause, never parked    |
  | not taken: `NotWritten(Crashed \| Undecodable)`         | counted; parked at `max_attempts`          |

  `Owed` settles the work like `Applied`: the line is delivered, and its
  answer is the owing state machine's to write. The rule applies to a call's
  row as to a line: a call begun is settled by its result, never parked.
  A command may be refused to whoever sent it: owed to a caller or an
  asker, parked for a person when told. What is heard and a timer are
  taken or set aside for a person: no tries and no pauses, and the later lines of its
  partition wait behind it for its reader, as behind any parked work. A
  deliberate crash is not a way to set aside: it is tried again after
  pauses before it parks.

- A person's skip moves the place (or spends the timer, or marks the
  call's row stored), writes the answer
  owed to an asker or the result owed to a caller, and records who and
  why, in one transaction.
- A person's act writes only while the work still waits, parked, where
  the person saw it: its line at its reader's place, its timer's instance
  armed, its call's row there. A retry or a skip of work that passed,
  that another person retried or skipped first, or whose timer's instance
  a run disarmed or replaced, writes nothing (no skip recorded, no answer,
  nothing spent or passed) and answers `NotParked`. Two acts on one piece
  of work at once, or an act and a turn of the partition that owes its
  answer, so write at most once: the asker hears one answer.
- A track is written only while its work waits at its place, timer or
  row: a copy whose
  turn failed never undoes a skip, a delivery or a firing that another
  made meanwhile.
- A listing never hides a store failure behind an empty list.
- **Copies.** Any number of copies of a system may run on one backend.
  `pending` claims what it offers, a place, a timer or a call, for this copy until
  the claim's lease lapses; another copy is offered it only then. Listing
  is taking: a process that only watches reads `watch`, not `pending`. Claims
  divide the work and never decide an outcome: two copies that perform
  one piece at once still apply it once, through the derived ids and the
  place moved in the commit. An outside call is the exception, because
  the world is not a turn: beginning it is the one write two copies
  cannot both make, so a call is performed at most once, whatever the
  claims. A copy that dies holds its work back for at
  most one lease; a copy that stops lets go of its claims (`release`), and
  holds back nothing but the calls it began. A claim is never extended, by listing again or
  otherwise; a lease that lapsed in a copy's hands is offered to the other
  copies at once and back to that copy only a lease later. So work
  claimed by a copy that cannot finish it is offered to others after at
  most one lease, whatever that copy does. Claims are written in the
  store; nothing in the core sleeps or keeps a process.
- How a place, a timer or a call is offered is one **schedule**: free,
  paused until a time (tried before), parked, or held by a copy until its
  lease. A call is also pending, or begun until its patience lapses; a
  call done is held no more. Both backends decide what is offered, claimed and when a copy
  wakes by the same rules over it (`backend.offered`, `backend.claimed`,
  `backend.wakes`).
- **What is kept.** History is kept for good: every record, every line,
  and the track of work a person parked or skipped, so the same id
  answers the same for ever and reconciliation can always judge. What the
  library holds only while work is open goes in the commit that closes
  the work, and nothing reads it after: an answer owed, once a turn
  settles it (the record holds the answer, which a command sent again
  hears); an outside call's own bookkeeping, once its result is stored or
  a person passes it over (a call with no such bookkeeping is done, and
  its result's record or its skip says how, so a late completion is
  refused as before); and what was counted of the tries of work tried
  again, once the work passes. A firing tried again or parked passes too
  when its run disarms its timer or arms it anew: that instance can never
  fire, so its track goes in that commit, and a firing parked leaves the
  parked list when its run drops or moves its deadline. A skip's track
  stays. An operator sees how much each state
  machine holds of each kind (`watch`). Nothing else is ever deleted,
  and some of it never may be, by age or otherwise:
  - a partition's count of lines and a timer's count of instances: the
    ids of deliveries, firings and calls are made from them, and a count
    begun again would give new work an old id, found recorded and taken
    as done;
  - a timer that fired: its row keeps the instant it fired at, which is
    what stops a run that declares the same deadline again from arming it
    anew and firing it in a loop;
  - a state, of the author's storage or the library's document: a state
    deleted is loaded again as the initial one, as if nothing had
    happened;
  - a reader's position (its place, its scan, where its edge starts): a
    position deleted reads from the first line again.

  History may grow past what is worth keeping close at hand. A later,
  optional step may move out old history, the lines every reader has
  passed, behind a floor that no reader and no new hearing goes below;
  it is not built. Until then a hearing from the beginning reads every
  fact its topic ever had.

- Work that waits, tried again after a pause, is not offered until the
  pause is over; `next_wake` reads, from indexes, when the earliest such
  thing falls due.

The reconciliation reads only. Its `Report` holds the violations and,
apart from them, what is parked, skipped or still being tried: work with a
person is not a violation. A `Violation` names exactly what and where: a
line lost; an ask unanswered, or answered twice; an answer without its
ask; a timer overdue past the grace, or spent without having fired; a skip
that did not pass; a line nobody reads; a state that does not load; a
broken business invariant. Every ask has exactly one answer: an ask
decided and answered in its turn has one answer line; an ask owed has
none while it is owed and exactly one once settled; an answer line
whose writer did not decide its ask, or a second one, is a violation,
whatever turn wrote it. A call is checked as an ask whose receiver is
the partition that called, and its result as the answer. A skipped ask
counts as delivered, and an answer a person skipped at its asker counts as
having its ask. Apart from the violations, the `Report` lists every
answer owed (`owed`), to an asker or a direct caller, with its age: an
answer never settled is the one failure a decision that owes can make,
and it is not hidden. An
`Invariant` is a named check over a `View`: a read of every partition of
a state machine a committed turn wrote, as it is when looked at.

## 6. A workflow

A workflow is a state machine whose runs wait on deadlines and come to rest.

```gleam
/// A move's effects cannot arm or disarm: what it waits on is `until`.
pub type Next(state, timer) {
  /// Wait in `state` for the deadlines `until`.
  Wait(state: state, until: Deadlines(timer), effects: List(Effect(NoTimer)))
  /// Rest in `state`: want nothing, with nothing armed.
  Rest(state: state, effects: List(Effect(NoTimer)))
  /// Keep in `state` the timers the run has armed, as they stand.
  Keep(state: state, effects: List(Effect(NoTimer)))
}
/// What a decision moves a run to, and when its command is answered.
pub type Answering(state, timer) {
  /// In this turn, wherever the run then stands.
  AnswerNow(next: Next(state, timer))
  /// When the run next rests: in this turn if it rests now, owed until
  /// then if it waits.
  AnswerAtRest(next: Next(state, timer))
}
pub type Deadline(timer) { Deadline(at: Timestamp, fires: timer) }
/// A set of deadlines that is never empty, one per timer.
pub opaque type Deadlines(timer)
pub fn deadline(at: Timestamp, fires: timer) -> Deadlines(timer)
pub fn also(deadlines: Deadlines(timer), at: Timestamp, fires: timer) -> Deadlines(timer)
pub fn deadlines(of: Deadlines(timer)) -> List(Deadline(timer))

/// A workflow's definition, on the state machine builder: its states are also
/// its changes.
pub type Defined(state, command, timer, answer, refusal) =
  shire.Defined(state, state, command, timer, answer, refusal)

/// The builder's `evolve` of a workflow: the state it moved to.
pub fn evolve(state: state, moved: state) -> state
/// Lift a workflow's rule for commands to the builder's `decide`.
pub fn deciding(decide: fn(state, Timestamp, command) -> Result(Answering(state, timer), refusal))
  -> fn(state, Timestamp, command) -> Decision(state, timer, refusal)
/// Lift a workflow's rule for what it hears, or for its timers, to the
/// builder's `react` or `fire`.
pub fn reacting(react: fn(state, Timestamp, input) -> Result(Next(state, timer), String))
  -> fn(state, Timestamp, input) -> Reaction(state, timer)
```

```gleam
shire.state_machine(
  named: contract.inbox_name(inbox),
  storage: storage.document(codec: states(),
    initial: fn(_partition) { New }),
  evolve: workflow.evolve,
)
|> shire.accepts(inbox, decide: workflow.deciding(decide))
|> shire.hears(hearings, react: workflow.reacting(react))
|> shire.timers(codec: timers(), fire: workflow.reacting(fire))
```

- A workflow is a state machine on the same builder; there is no second
  runtime and no second entry point. Its rules are written on its own
  state and lifted: `deciding` may refuse a command (`Error(refusal)`);
  `reacting` takes what is heard or a timer come due, or sets it aside
  for a person with the reason (`Error(because)`, lifted to `SetAside`),
  moving nothing. Each sees every input in every state: a run that rests
  still hears a late answer, and may correct its record or go back to a
  wait. There is no end and no frozen state. A run's stored state is its
  own state, nothing else.
- **Its deadlines are its timers, and only there.** A deadline fires a
  value of the state machine's timer type, the one `timers` declared with its
  codec; it is the partition's timer row of that value, at its instant.
  The run's record holds no copy of them: the `armed` of `system.read`
  is what a screen shows the run waits on.
- A run **waits** or **rests**. A wait names a non-empty set of deadlines,
  each an instant and the timer it fires; a wait without a deadline
  cannot be built. One timer is one deadline: naming a timer again in a
  set replaces its instant. A run rests exactly when nothing of it is
  armed. An instant is kept to the microsecond, as a store keeps it.
- **The library keeps the difference, from the rows.** A move's turn
  reads the partition's timer rows, armed and fired, and leaves them as
  the move says. A `Wait` disarms each timer it does not name (forgetting
  it, fired or not), and arms each deadline whose row holds another
  instant or none; a deadline whose row holds its instant, armed or
  fired, moves nothing. A `Rest` disarms them all. A `Keep` changes
  nothing. A row whose timer no longer reads is set aside as section 2
  says. The move's own effects cannot touch its timers: their timer
  type is `NoTimer`, which has no value, so an arming or disarming among
  them does not compile, and the timers end as the move says.
- **A deadline fires once.** A deadline that fired is spent: its row
  keeps its instant, fired. Declared again unchanged, by the firing's own
  turn or a later one, by a `Wait` or a `Keep`, it is not armed again, so
  it can never fire in a loop. To wait again on the same timer, a run
  names a new instant, or drops the timer in one move and names it in a
  later one.
- An earlier instance of a deadline never reaches `fire`: a moved or
  dropped deadline is disarmed or armed anew in the move's own commit, and
  a timer fires only if its instance is still the armed one.
- A late command is refused by its time: `decide` is given the turn's
  instant and the run's state, never its deadlines, so a state that must
  refuse late commands carries the instant its rules compare the turn's
  with. A timer is only a wake-up.
- **The rules say when each command is answered.** A command answered
  now (`AnswerNow`) is answered in its turn (`Accept`) wherever the run
  then stands. A command answered at rest (`AnswerAtRest`) is owed
  (`Owe`) until the run next rests, which may be its own turn. The
  answering changes nothing else: the move, its changes and its effects
  are the same either way. Every move after which nothing of the run is
  armed, by `decide`, `react` or `fire`, settles every answer the
  partition owes (`settle_all`), after the move's own effects: the
  firing of the last deadline that keeps its timers rests, and settles.
  Each answer, given now or settled, is the state machine's `answer` of the
  command asked, the run after the move that answers it and the move's
  changes. An answer given in its turn is never owed, so a later rest
  never settles it again, nor disturbs what was owed before it; the same
  id sent again answers it from its record. There is no notion of the
  command that started a run: the ask that took a resting run to a wait
  and an ask answered at rest that a waiting run accepted later are both
  answered at its next rest; a refused command is answered in its turn,
  as anywhere; a tell owes nobody. A run that rests and is moved back to
  a wait by something heard late owes nothing for it. The workflow never
  names what it owes, and `Next` says nothing of it.
- **A run owes only while something of it is armed**, by the rule above,
  so no app checks it; the conformance scenarios do, on every backend.
  The one exception is a person's: a skip of the last deadline, whose
  firing was set aside, leaves the run owing with nothing armed until its
  next move, and `reconcile` lists the skip and the owed answers apart,
  as no violation.
- **The rules are tested as written.** `Next`, `Answering` and their
  effects are values that compare with `==`; an expected effect is built
  as the rules build it. The lifted decision adds where the run stands,
  which only the library builds, so a test of the lifting tests the
  library. Whether an answer at rest is given in its turn is not a value
  of the rules: a `Rest` is, a `Wait` or a `Keep` is when the turn finds
  nothing armed after it, which it reads from the timer rows. That is
  tested through a system (`Applied` or `Owed`) or a simulation.
- **Workflows compose by asking.** A parent run asks a child in a move's
  effects and hears its answer (`on_answer`) in a turn of its own, in the
  partition that asked. A child that answers at rest owes the ask while it
  waits; the move that rests it, by a command or its own deadline,
  answers. Fan-out is several asks in one move; the join is the parent's
  rules: each answer but the last keeps the run waiting, and the last
  rests it, which answers the parent's own caller if it answers at rest.
  There is no join primitive. A parent whose deadline fires first moves
  by its timer's rule, and a rest then answers its caller once; its
  children are not stopped, and each answers it when it rests. The parent
  hears such a late answer by its rules: keeping, correcting or waiting
  again never answers its caller twice, and one it cannot take is set
  aside for a person, parked, as `reconcile` lists it.

## 7. Backends and testing

- `shire/memory`: `backend(clock)`, a manual clock, `storage`, `snapshot`,
  `stop`.
- What the types refuse is kept as proofs: each file of
  [negative/](negative/) is code that must not compile (a command sent to
  a state machine that accepts nothing, a timer armed where none was declared
  or of another type or in a workflow's move, an inbox or timers declared
  twice, a hearing without its `react`, ...), beside the error the compiler
  gave for it.
  `scripts/negative.sh` builds each alone against this package and fails
  when one compiles or is refused otherwise.
- The port's `document` gives, for the handle of a turn or a query, the
  partition's one document: its text, if any, whether it may be written,
  and its writing, in the turn's own transaction. Every backend implements
  it, so `storage.document` runs on any.
- Other backends are packages of their own, built on the public API alone:
  the port (`shire/backend`), a storage's turn (`backend.native_of`,
  `backend.storage_turn`) and ids kept by their keys
  (`backend.id_from_key`). Each proves itself on the scenarios every
  backend must pass, which name no backend: the package
  `shire_conformance` in `conformance/`, apart from this one, which
  never depends on it. A backend gives its rig (`shire_conformance/rig`)
  to the runner, `shire_conformance.tests(on: rig)`, in one test module:
  how to make a fresh backend on a manual clock, sharing nothing with any
  made before, and how to read what a partition holds outside its
  storage, as committed; a rig's storage keeps any state, as values on
  memory and as a document (`storage.document`) on any other backend.
  Each scenario runs as a test of its own, named after the scenario and
  the backend. A scenario is a private function listed in its module's
  `scenarios()`, so one left out is a function the build reports as
  unused; the package's own tests check that every module of scenarios
  is in the run, and run them all on memory. The Postgres backend is
  one, `shire_postgres` in `postgres/`, whose own design
  ([postgres/docs/design.md](../postgres/docs/design.md)) says how it
  keeps each promise of the port.
- `shire/driver`: the one process the library owns. It runs a started
  system: it takes at most a batch from `pending`, performs it up to the
  first piece the store fails, backs off
  while the store fails (doubling, within bounds), sleeps until
  `next_wake` and at most a longest sleep (other copies' work wakes
  nobody), wakes early on `nudge` (dropped when it does not run; a burst
  is one round), and stops after its round, releasing
  what it took and did not do, on `stop` and on its supervisor's
  shutdown alike. Its start reads no store, so a store outage never
  spends a supervisor's restarts. As a supervisor's child it is
  restarted when it dies, never after `stop`; restarted, it takes at once
  what it had claimed, since claims belong to the started system, not to
  its process. Every instant it compares is the
  backend's (`system.now`); only what schedules a wake-up is injected
  (`Time(after)`). Its `Status` is data: rounds, work done,
  settled, stale and dropped, failures, the last error, the backoff, when
  it wakes.

  ```gleam
  pub fn start(system: System(o), options: Options, time: Time)
    -> Result(actor.Started(Subject(Message)), actor.StartError)
  pub fn supervised(system: System(o), options: Options, time: Time)
    -> supervision.ChildSpecification(Subject(Message))
  pub fn nudge(driver: Subject(Message)) -> Nil
  /// `Error(Nil)`: the driver does not run, or did not answer within.
  pub fn status(driver: Subject(Message), within: Int) -> Result(Status, Nil)
  pub fn stop(driver: Subject(Message), within: Int) -> Nil
  ```

  None of `nudge`, `status` and `stop` crashes its caller when the driver
  does not run: a nudge is dropped, a status is an error, a stop does
  nothing. Whoever sends a command and wants it relayed at once nudges
  the driver; nothing else wakes it but its own sleep.

- `shire/simulation`: a seeded scheduler over `pending` and `perform`, on
  the memory backend and its manual clock by default (`run_on` takes
  another backend). It chooses the order, repeats work, performs stale
  work, resends commands, advances the clock, and injects the failures a
  real backend produces: a lost commit, a lost commit reply, a refused
  turn, failed reads, bookkeeping (a call's beginning included) lost or
  done with its answer lost, and outside calls that answer uncertain,
  crash, or take long by the run's clock while another copy takes work. A
  call performed twice under one id fails the run. A
  script is the outside world as data: commands, clock advances, a
  person's retries and skips. Other copies take work beside it: one that
  dies with what it took, and one whose every write fails and which keeps
  taking work to the end; the run must still come to rest, with nothing
  held back by that copy. After the script the run must come to rest;
  then the reconciliation and the scenario's invariants are checked. A
  failure carries its seed, its trace and the backend it ran on, replays
  exactly on that backend, and can be shrunk.

  Outside calls may also be taken: by the seed, a performance takes its
  call and the scheduler completes it later as a step of its own, before
  its patience lapses or after, once or again with the same or another
  result, with the completion's commit or its reply lost, or never. The
  run fails if a call is performed twice under one id, if a call has
  other than exactly one result stored, or if a completion answered
  `Completed` and the result stored is not the one it gave. A command
  answered `Owed` and sent again hears `Owed` or, once settled,
  `Applied`, and an `Applied` never changes after. A run that comes to
  rest with an answer still owed fails, as work still parked does,
  unless the scenario expects it: once the clock passed every deadline
  and every patience, a state machine that settles what it owes owes nothing.

## 8. What is refused by design

- A command over two partitions of one state machine: use a message.
- A recurring timer primitive: `fire` arms the next one.
- Sending what a state machine hears or one of its timers, or refusing one:
  they are the state machine's own, taken or set aside for a person.
- A codec of what a state machine hears: it is never written. Only a timer has
  a codec.
- A placeholder for a capability a state machine does not use: what it does
  not accept, hear or arm, it does not declare.
- Putting a decision off: a state machine that must wait records it in its
  state. Owing an answer does not put a decision off: the command is
  decided and applied in its turn; only its answer is written later.
- A refusal written after the command's turn: a later "no" is a value of
  the answer type.
- An answer value in an effect, or a token for an answer owed handed to
  a decision: the command names the answer owed, and the state machine's one
  `answer` writes it.
- A person's skip of an answer owed: it is the owing state machine's to settle,
  through a command a person sends it.
- Order among a partition's calls to the world.
- An end of a workflow's run that nothing may correct: a run rests.
- Ordering across partitions.
- Read-your-writes across state machines. Within a state machine, `read` after
  `Applied` sees it.
- A cycle check of the plan: rules are functions, so the graph of what
  they send cannot be read from a plan; depth bounds a chain instead.
- A state machine that times out on another state machine's silence: the owner
  of a deadline announces its lapse.
- Event sourcing, replayed workflows, transactions across state machines, a
  process per partition.
- An entry that writes a command inside the caller's own transaction: the
  outside event is the command, sent under its origin's id, and an
  application whose table must stay the origin records what it still has
  to send in its own transaction and sends until answered
  ([adopting.md](adopting.md)). It comes back if several boundaries repeat
  that with no prospect of moving their origin into a state machine.
- What the core does not own. The core has no codec combinators: a
  `Codec` is a pair of functions, and the library gives codecs only for
  its own types (`contract.nothing`). Codec helpers
  over a JSON library, decision points and job-queue integration are
  companion packages, shaped by a first real use, not by the core.

## 9. Open

1. Relay throughput and backpressure: the benchmarks decide.
2. A system reads every member's store itself: state machines split across
   services are not supported.
3. The pool library (pgo 0.20, the latest) keeps a dead connection after
   the server closes one, for good. Every operation, a turn or a read,
   gets its connection one way: one whose connection turns out closed
   before anything of it reached the database is tried again on another
   checkout, a millisecond later, at most three times in all. Each time
   the server closes a connection, the pool keeps one more dead one.
4. A run that rests may still ask or call: it waits for an answer with no
   deadline. The answer always comes (an ask is answered or passed over
   by a person; a call's result is stored within its patience), and
   `react` hears it in any state, so nothing is lost; but nothing in the
   types says that a rest wants nothing.
5. A state machine's place in a source is one per source partition, whatever
   it reads there, so that a fact and a tell of one partition keep their
   order. So a hearing from the beginning added to a state machine that already
   reads that source reads only what its places have not passed; and a
   hearing removed passes its topic's unread lines without a word. Lag is
   counted per source, not per topic, for the same reason.
6. A chain that waits for the clock, or for an outside call's result, at
   every step is not bounded by depth, and may fan out at each step.
7. A direct caller learns that an owed answer was settled only by
   sending its id again; each such send takes the partition's lock and
   writes nothing. Whether a read of an answer by id, without the lock,
   earns its place is open, until a caller polls often enough to say.
