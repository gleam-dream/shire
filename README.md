# shire

[![CI](https://github.com/gleam-dream/shire/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/shire/actions/workflows/ci.yml)

shire is a small Gleam library for the isolated state machines a business
area is built of: each state machine's pure rules decide, per partition, on its
commands, react to what it hears and fire its own timers, one transaction
per turn under a partition lock, with a transactional outbox and a relay,
timers as rows, workflows whose runs wait on deadlines, and a
reconciliation, on a backend behind one port, with an in-memory backend
used for deterministic simulation testing. It targets Erlang. The Postgres
backend is a package of its own, `shire_postgres` in
[postgres/](postgres/), built on this library's public API alone.

One word, one meaning: a **state machine** is what `shire.state_machine` builds,
one state type and one partition key, and the running instance of it. The owner
of a business area, often called a context, may hold several state machines
(orders keyed by order, invoices keyed by invoice); shire builds and runs the
state machines, and has no notion of the context that owns them.

**Status:** under design. State machines, their turns, and the stepping of their
facts, tells, asks and answers, answers owed and settled later, outside calls,
and timers run on the in-memory backend, as do workflows, the timers a
partition has armed, and the reconciliation. Every backend runs the same
scenarios, the package `shire_conformance` in
[conformance/](conformance/): on memory in that package's own tests, on
Postgres in the Postgres package's. The deterministic simulation runs on the in-memory backend, or on
any backend given (`simulation.run_on`). A supervised driver (`shire/driver`)
runs a started system in each copy of a service.
[docs/design.md](docs/design.md) is the accepted design;
[docs/operating.md](docs/operating.md) says how to run it;
[docs/adopting.md](docs/adopting.md) says how to put a state machine
beside existing code.

## Using it

A state machine is defined with one builder: `shire.state_machine` names it,
says where its states are kept and how a change moves one, and each capability
it uses is added when used: `accepts` an inbox and the `decide` of its commands,
`hears` what others announce or answer with the `react` that takes it, `timers`
with their codec and the `fire` that takes one come due. What a state machine
does not use, it does not declare.

A state machine's name belongs to its inbox, the contract other state
machines import to send to it, so a definition states it once by reading
it there: `named: contract.inbox_name(inbox())`. Nothing forces that: a
definition may still name itself, and one whose name differs from its
inbox's is refused when the system starts (`InboxOfAnotherName`). A state
machine with no inbox names itself, or, if it announces, takes the name of
the topic its listeners import (`contract.topic_name`).

The smallest state machine: bank accounts, one per partition, each kept as one
document (`storage.document`, on any backend) and decided by rules that
need neither the time nor any effect (`shire.plain`). This is
`test/readme_account.gleam`, run by `test/readme_test.gleam`:

```gleam
import gleam/int
import gleam/string
import gleam/time/timestamp
import shire
import shire/contract.{type DecodeError, Codec, DecodeError}
import shire/memory
import shire/storage
import shire/system

pub type Account {
  Account(balance: Int)
}

pub type Command {
  Deposit(account: String, amount: Int)
  Withdraw(account: String, amount: Int)
}

pub type Change {
  Deposited(amount: Int)
  Withdrawn(amount: Int)
}

pub type Refusal {
  Short(balance: Int)
}

// The rules: no time, no effects.
pub fn decide(
  account: Account,
  command: Command,
) -> Result(List(Change), Refusal) {
  case command {
    Deposit(amount:, ..) -> Ok([Deposited(amount)])
    Withdraw(amount:, ..) if amount > account.balance ->
      Error(Short(account.balance))
    Withdraw(amount:, ..) -> Ok([Withdrawn(amount)])
  }
}

pub fn evolve(account: Account, change: Change) -> Account {
  case change {
    Deposited(amount) -> Account(account.balance + amount)
    Withdrawn(amount) -> Account(account.balance - amount)
  }
}

// One account per partition, kept as one document: its balance as text.
pub fn accounts() {
  let balances =
    Codec(
      encode: fn(account: Account) { int.to_string(account.balance) },
      decode: fn(text) { amount_of(text, Account) },
    )
  shire.state_machine(
    named: contract.inbox_name(inbox()),
    storage: storage.document(codec: balances, initial: fn(_) { Account(0) }),
    evolve:,
  )
  |> shire.accepts(inbox(), decide: shire.plain(decide))
}

// The commands as text, each to the partition of its account; a refusal
// as the balance that was short.
pub fn inbox() {
  contract.inbox(
    of: contract.name("accounts"),
    commands: Codec(
      encode: fn(command) {
        case command {
          Deposit(account, amount) ->
            "deposit|" <> account <> "|" <> int.to_string(amount)
          Withdraw(account, amount) ->
            "withdraw|" <> account <> "|" <> int.to_string(amount)
        }
      },
      decode: fn(text) {
        case string.split(text, "|") {
          ["deposit", account, amount] -> amount_of(amount, Deposit(account, _))
          ["withdraw", account, amount] ->
            amount_of(amount, Withdraw(account, _))
          _ -> Error(DecodeError("not a command: " <> text))
        }
      },
    ),
    key: fn(command: Command) { contract.partition(command.account) },
  )
  |> contract.refusing(
    with: Codec(
      encode: fn(short: Refusal) { int.to_string(short.balance) },
      decode: fn(text) { amount_of(text, Short) },
    ),
  )
}

fn amount_of(text: String, make: fn(Int) -> a) -> Result(a, DecodeError) {
  case int.parse(text) {
    Ok(amount) -> Ok(make(amount))
    Error(Nil) -> Error(DecodeError("not an amount: " <> text))
  }
}

pub fn run() -> #(shire.Answer(Nil, Refusal), Int) {
  let origins = Codec(encode: fn(by: String) { by }, decode: Ok)
  let #(plan, handle) = system.plan(origins:) |> system.add(accounts())
  let clock = memory.clock(at: timestamp.from_unix_seconds(0))
  let assert Ok(running) = system.start(plan, on: memory.backend(clock))
  let assert Ok(accounts) = system.get(running, handle)

  let send = fn(id, command) {
    system.send(accounts, contract.id(id), "ana", command)
  }
  let assert shire.Applied(Nil) = send("d1", Deposit("a1", 50))
  let assert shire.Applied(Nil) = send("w1", Withdraw("a1", 20))
  let short = send("w2", Withdraw("a1", 40))
  let assert Ok(read) = system.read(accounts, contract.partition("a1"))
  #(short, read.state.balance)
}
```

Two state machines on the memory backend: `orders` takes a direct command, sent
with its origin (who sent it and why), and announces a fact; `totals` accepts no
command (sending it one does not compile), hears the fact, and adds it up.
`system.settle` performs the pending work, here the one delivery; an application
runs a `shire/driver` under its supervisor instead. This is
`test/readme_example.gleam`, run by `test/readme_test.gleam`:

```gleam
import gleam/int
import gleam/string
import gleam/time/timestamp
import shire.{Accept, Applied, Reaction, Refuse}
import shire/contract.{Codec, DecodeError}
import shire/memory
import shire/system

// An amount written as text.
fn amounts() {
  Codec(encode: int.to_string, decode: fn(text) {
    case int.parse(text) {
      Ok(amount) -> Ok(amount)
      Error(Nil) -> Error(DecodeError("not an amount: " <> text))
    }
  })
}

// Orders: a direct command places one, and a fact says so.
pub type Place {
  Place(order: String, amount: Int)
}

pub type TooSmall {
  TooSmall
}

pub fn placed() {
  contract.topic(of: contract.name("orders"), kind: "placed", codec: amounts())
}

pub fn orders() {
  let inbox =
    contract.inbox(
      of: contract.name("orders"),
      commands: Codec(
        encode: fn(command: Place) {
          command.order <> ":" <> int.to_string(command.amount)
        },
        decode: fn(text) {
          case string.split_once(text, ":") {
            Ok(#(order, amount)) ->
              case int.parse(amount) {
                Ok(amount) -> Ok(Place(order, amount))
                Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
              }
            Error(Nil) -> Error(DecodeError("not an order: " <> text))
          }
        },
      ),
      key: fn(command: Place) { contract.partition(command.order) },
    )
    |> contract.refusing(
      with: Codec(encode: fn(_) { "too small" }, decode: fn(_) { Ok(TooSmall) }),
    )
  shire.state_machine(
    named: contract.inbox_name(inbox),
    storage: memory.storage(fn(_) { False }),
    evolve: fn(_placed, _amount) { True },
  )
  |> shire.accepts(inbox, decide: fn(placed_already: Bool, _at, command: Place) {
    case command.amount > 0, placed_already {
      False, _ -> Refuse(TooSmall)
      True, True -> Accept([], [])
      True, False ->
        Accept([command.amount], [shire.announce(placed(), command.amount)])
    }
  })
}

// Totals: hears every order placed, and adds it up in one partition. It
// only listens: it has no inbox to take its name from, so it names itself,
// and nothing can be sent to it.
pub fn totals() {
  shire.state_machine(
    named: contract.name("totals"),
    storage: memory.storage(fn(_) { 0 }),
    evolve: fn(total, amount) { total + amount },
  )
  |> shire.hears(
    [
      shire.on_fact(placed(), from: shire.FromBeginning, as_heard: fn(heard) {
        let amount = heard.fact
        [#(contract.partition("all"), amount)]
      }),
    ],
    react: fn(_total, _at, amount: Int) { Reaction([amount], []) },
  )
}

// Who sent a direct command, and why.
pub type Origin {
  Origin(by: String, because: String)
}

pub fn run() -> Int {
  let origins =
    Codec(
      encode: fn(origin: Origin) { origin.by <> "\n" <> origin.because },
      decode: fn(text) {
        case string.split_once(text, "\n") {
          Ok(#(by, because)) -> Ok(Origin(by:, because:))
          Error(Nil) -> Error(DecodeError("not an origin: " <> text))
        }
      },
    )
  let #(plan, orders_handle) = system.plan(origins:) |> system.add(orders())
  let #(plan, totals_handle) = system.add(plan, totals())
  let clock = memory.clock(at: timestamp.from_unix_seconds(0))
  let assert Ok(running) = system.start(plan, on: memory.backend(clock))
  let assert Ok(orders) = system.get(running, orders_handle)
  let assert Ok(totals) = system.get(running, totals_handle)

  let ana = Origin(by: "ana", because: "the customer phoned")
  let assert Applied(Nil) =
    system.send(orders, contract.id("o1"), ana, Place("o1", 30))
  // Deliver the fact: totals hears it in a turn of its own.
  let assert Ok(_) = system.settle(running)
  let assert Ok(read) = system.read(totals, contract.partition("all"))
  read.state
}
```

## Composing workflows

A workflow (`shire/workflow`) is a state machine whose runs wait on deadlines
and come to rest. Workflows compose by asking: a run of the parent asks a
run of the child in a move's effects (`shire.ask`), and declares that it
hears the answer (`shire.on_answer`). The child answers at rest
(`AnswerAtRest`): while its run waits, the ask is owed; the move that
rests it, by a command or by its own deadline, answers. The parent hears
that answer in a turn of its own, in the partition that asked, and its
reaction moves its run.

Fan-out is several asks in one move. The join is in the parent's rules:
each answer but the last keeps the run waiting (`Keep`), and the last one
rests it. A parent that answers at rest too is answered to its own caller
by that rest, so a caller of the parent is owed until every child has
answered.

A parent whose deadline fires before every child has answered moves by
its timer's rule; if that rests it, its caller is answered then, once.
The children are not stopped: each still owes the parent, and answers
when it rests, by a command or its own deadline. The parent hears such a
late answer by its rules: keeping its record, correcting it or waiting
again never answers its caller twice, and an answer it cannot take
(`Error`) is set aside for a person, which `system.reconcile` lists apart
as parked.

A run owes only while it waits on something armed; the library holds
that, so an app does not check it. Test a workflow's rules as written:
their `Next`, `Answering` and effects compare with `==`, an expected
effect built as the rules build it. Whether an answer at rest is given in
its turn depends on the run's timers, which only its turn reads, so test
that through a system, where `system.send` answers `Applied` or `Owed`.

Here a job asks two tasks to start in one move, and answers how many
finished once both have answered. This is `test/readme_compose.gleam`,
run by `test/readme_test.gleam`; the conformance scenarios in
`conformance/src/shire_conformance/workflow_answer.gleam` prove the same
on every backend:

```gleam
import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire
import shire/contract.{type Reply, Answered, Codec, DecodeError}
import shire/memory
import shire/system
import shire/workflow.{AnswerAtRest, Keep, Rest, Wait}

// A task: started, it waits an hour to be finished, and answers at rest.
pub type Task {
  Idle
  Working
  Finished
  Missed
}

pub type TaskCommand {
  Start(task: String)
  Finish(task: String)
}

pub type Late {
  Late
}

pub fn tasks() {
  contract.inbox(
    of: contract.name("tasks"),
    commands: Codec(
      encode: fn(command) {
        case command {
          Start(task) -> "start|" <> task
          Finish(task) -> "finish|" <> task
        }
      },
      decode: fn(text) {
        case string.split_once(text, "|") {
          Ok(#("start", task)) -> Ok(Start(task))
          Ok(#("finish", task)) -> Ok(Finish(task))
          _ -> Error(DecodeError("not a task command: " <> text))
        }
      },
    ),
    key: fn(command: TaskCommand) { contract.partition(command.task) },
  )
  |> contract.answering(
    Codec(
      encode: fn(task) {
        case task {
          Finished -> "finished"
          _ -> "missed"
        }
      },
      decode: fn(text) {
        case text {
          "finished" -> Ok(Finished)
          _ -> Ok(Missed)
        }
      },
    ),
  )
}

pub fn task_state_machine() {
  shire.state_machine(
    named: contract.inbox_name(tasks()),
    storage: memory.storage(fn(_) { Idle }),
    evolve: workflow.evolve,
  )
  |> shire.accepts_answering(
    tasks(),
    decide: workflow.deciding(fn(task, at, command) {
      case task, command {
        Idle, Start(_) -> {
          let late = timestamp.add(at, duration.hours(1))
          Ok(
            AnswerAtRest(
              Wait(
                Working,
                until: workflow.deadline(at: late, fires: Late),
                effects: [],
              ),
            ),
          )
        }
        Working, Finish(_) -> Ok(AnswerAtRest(Rest(Finished, [])))
        _, _ -> Ok(AnswerAtRest(Keep(task, [])))
      }
    }),
    answer: fn(_command, task, _changes) { task },
  )
  |> shire.timers(
    codec: Codec(encode: fn(_) { "late" }, decode: fn(_) { Ok(Late) }),
    fire: workflow.reacting(fn(task, _at, _late) {
      case task {
        Working -> Ok(Rest(Missed, []))
        _ -> Ok(Keep(task, []))
      }
    }),
  )
}

// A job: one move asks every task to start (the fan-out), and the job
// waits a day; the last answer to arrive rests it (the join), which
// answers whoever ran it.
pub type Job {
  New
  Waiting(on: List(String), finished: Int)
  Done(finished: Int)
  GaveUp
}

pub type Run {
  Run(job: String, tasks: List(String))
}

pub type TaskAnswered {
  TaskAnswered(task: String, reply: Reply(Task, Nil))
}

pub type GiveUp {
  GiveUp
}

pub fn jobs() {
  contract.inbox(
    of: contract.name("jobs"),
    commands: Codec(
      encode: fn(run: Run) { string.join([run.job, ..run.tasks], "|") },
      decode: fn(text) {
        case string.split(text, "|") {
          [job, ..tasks] -> Ok(Run(job, tasks))
          [] -> Error(DecodeError("not a run: " <> text))
        }
      },
    ),
    key: fn(run: Run) { contract.partition(run.job) },
  )
  |> contract.answering(
    Codec(encode: int.to_string, decode: fn(text) {
      case int.parse(text) {
        Ok(finished) -> Ok(finished)
        Error(Nil) -> Error(DecodeError("not a count: " <> text))
      }
    }),
  )
}

fn run_job(job: Job, at: Timestamp, run: Run) {
  case job {
    New -> {
      let give_up = timestamp.add(at, duration.hours(24))
      Ok(
        AnswerAtRest(Wait(
          Waiting(on: run.tasks, finished: 0),
          until: workflow.deadline(at: give_up, fires: GiveUp),
          effects: list.map(run.tasks, fn(task) {
            shire.ask(tasks(), Start(task))
          }),
        )),
      )
    }
    _ -> Ok(AnswerAtRest(Keep(job, [])))
  }
}

fn hear_task(job: Job, _at: Timestamp, heard: TaskAnswered) {
  case job {
    Waiting(on:, finished:) -> {
      let on = list.filter(on, fn(task) { task != heard.task })
      let finished = case heard.reply {
        Answered(Finished) -> finished + 1
        _ -> finished
      }
      case on {
        [] -> Ok(Rest(Done(finished), []))
        _ -> Ok(Keep(Waiting(on:, finished:), []))
      }
    }
    _ -> Ok(Keep(job, []))
  }
}

pub fn job_state_machine() {
  shire.state_machine(
    named: contract.inbox_name(jobs()),
    storage: memory.storage(fn(_) { New }),
    evolve: workflow.evolve,
  )
  |> shire.accepts_answering(
    jobs(),
    decide: workflow.deciding(run_job),
    answer: fn(_run, job, _changes) {
      case job {
        Done(finished) -> finished
        _ -> 0
      }
    },
  )
  |> shire.hears(
    [
      shire.on_answer(tasks(), fn(asked: TaskCommand, reply) {
        TaskAnswered(asked.task, reply)
      }),
    ],
    react: workflow.reacting(hear_task),
  )
  |> shire.timers(
    codec: Codec(encode: fn(_) { "give up" }, decode: fn(_) { Ok(GiveUp) }),
    fire: workflow.reacting(fn(job, _at, _give_up) {
      case job {
        Waiting(..) -> Ok(Rest(GaveUp, []))
        _ -> Ok(Keep(job, []))
      }
    }),
  )
}

pub fn run() -> List(shire.Answer(Int, Nil)) {
  let origins = Codec(encode: fn(by: String) { by }, decode: Ok)
  let #(plan, task_handle) =
    system.plan(origins:) |> system.add(task_state_machine())
  let #(plan, job_handle) = system.add(plan, job_state_machine())
  let clock = memory.clock(at: timestamp.from_unix_seconds(0))
  let assert Ok(running) = system.start(plan, on: memory.backend(clock))
  let assert Ok(task_runs) = system.get(running, task_handle)
  let assert Ok(job_runs) = system.get(running, job_handle)

  let run = fn() {
    system.send(job_runs, contract.id("r1"), "ana", Run("j1", ["a", "b"]))
  }
  let finish = fn(task) {
    system.send(task_runs, contract.id(task), "ana", Finish(task))
  }
  // Owed while the job waits; the same id sent again reads where it stands.
  let started = run()
  let assert Ok(_) = system.settle(running)
  let assert shire.Applied(Finished) = finish("a")
  let assert Ok(_) = system.settle(running)
  let one_back = run()
  let assert shire.Applied(Finished) = finish("b")
  let assert Ok(_) = system.settle(running)
  [started, one_back, run()]
}
```

## Beside existing code

Code outside a state machine, with tables of its own, hands it an outside
event as the command itself, under the id its origin already has, so that
its own write and the command cannot come apart; a table that existing
code reads is written from what the state machine stores or announces.
[docs/adopting.md](docs/adopting.md) shows how, with the fallback for a
table that must stay the origin.

## Running the tests

```sh
nix develop --command gleam test
```

That runs this library's own tests. The scenarios every backend runs are
the package `shire_conformance` in `conformance/`; its tests run every
scenario on the in-memory backend, beside the tests on memory that use the
same fixtures:

```sh
nix develop --command sh -c 'cd conformance && gleam test'
```

A backend of its own package proves itself with one test module that
gives its rig to the runner, `shire_conformance.tests(on: rig)`, as the
Postgres package's `postgres/test/conformance_test.gleam` does. Each
scenario is a test of its own, and a failure names the scenario and the
backend. The Postgres package runs them on Postgres, beside its own
tests; start its private test cluster first, and stop it after:

```sh
nix develop --command sh -c 'cd postgres && scripts/test-db.sh start && SHIRE_REQUIRE_POSTGRES=1 gleam test; s=$?; scripts/test-db.sh stop; exit $s'
```

Without a test cluster, its run says the Postgres tests were skipped;
`SHIRE_REQUIRE_POSTGRES=1` makes a missing test database fail the run
instead.

## The long simulation

The simulation runs each of its seven scenarios over 150 seeds with every fault
on. To run more, and to print how many seeds a second each scenario runs:

```sh
SHIRE_SEEDS=5000 nix develop --command sh -c 'cd conformance && gleam test'
```

`SHIRE_SEEDS` reaches those seven scenarios only. The reference flow's
simulation in the tests runs 8 seeds, set by `SHIRE_FLOW_SEEDS`; its long
sweep runs on its own, with `FIRST` and `SEEDS`:

```sh
FIRST=1 SEEDS=2000 nix develop --command sh -c 'cd conformance && gleam run -m flow_simulate'
```

A failing seed prints one line that names the seed and how to run it again;
`simulation.replay` reruns a failure from its trace exactly, and
`simulation.shrink` makes it smaller.
