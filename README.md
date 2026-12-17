# shire

[![CI](https://github.com/gleam-dream/shire/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/shire/actions/workflows/ci.yml)

shire is a small Gleam library for the isolated state machines a business
area is built of: each machine's pure rules decide, per partition, on its
commands, react to what it hears and fire its own timers, one transaction
per turn under a partition lock, with a transactional outbox and a relay,
timers as rows, workflows whose runs wait on deadlines, and a
reconciliation, on a backend behind one port, with an in-memory backend
used for deterministic simulation testing. It targets Erlang. The Postgres
backend is a package of its own, `shire_postgres` in
[postgres/](postgres/), built on this library's public API alone.

One word, one meaning: a **machine** is what `shire.machine` builds, one
state type and one partition key, and the running instance of it. The
owner of a business area, often called a context, may hold several
machines (orders keyed by order, invoices keyed by invoice); shire builds
and runs the machines, and has no notion of the context that owns them.

**Status:** under design. Machines, their turns, and the stepping of their
facts, tells, asks and answers, answers owed and settled later, outside calls,
and timers run on the in-memory backend, as do workflows, the timers a
partition has armed, and the reconciliation. Every backend runs the same
scenarios, the package `shire_conformance` in
[conformance/](conformance/): on memory in that package's own tests, on
Postgres in the Postgres package's. The deterministic simulation runs on the in-memory backend, or on
any backend given (`simulation.run_on`). A supervised driver (`shire/driver`)
runs a started system in each copy of a service.
[docs/design.md](docs/design.md) is the accepted design;
[docs/operating.md](docs/operating.md) says how to run it.

## Using it

A machine is defined with one builder: `shire.machine` names it, says
where its states are kept and how a change moves one, and each capability
it uses is added when used: `accepts` an inbox and the `decide` of its
commands, `hears` what others announce or answer with the `react` that
takes it, `timers` with their codec and the `fire` that takes one come
due. What a machine does not use, it does not declare.

The smallest machine: bank accounts, one per partition, each kept as one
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
  shire.machine(
    named: contract.name("accounts"),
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

Two machines on the memory backend: `orders` takes a direct command, sent with
its origin (who sent it and why), and announces a fact; `totals` accepts no
command (sending it one does not compile), hears the fact, and adds it up. `system.settle` performs the pending work, here the one
delivery; an application runs a `shire/driver` under its supervisor
instead. This is `test/readme_example.gleam`, run by
`test/readme_test.gleam`:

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
  shire.machine(
    named: contract.name("orders"),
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
// only listens: it has no inbox, and nothing can be sent to it.
pub fn totals() {
  shire.machine(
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
