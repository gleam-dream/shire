# canton

canton (working name) is a small Gleam library that turns a business area into
an isolated context: pure rules per partition that decide on its commands
and react to its own signals, one transaction per turn under a partition lock, a transactional outbox with a relay, timers
as rows, workflows as state machines, and a reconciliation, on a Postgres
backend or an in-memory twin used for deterministic simulation testing. It
targets Erlang.

**Status:** under design. Contexts, their turns, and the stepping of their
facts, tells, asks and answers, outside calls, and timers run on the in-memory
backend and on the Postgres backend, as do workflows, the timers a partition
has armed, and the reconciliation. The deterministic simulation runs on the
in-memory backend; one of its scenarios also runs on Postgres. A supervised
driver (`canton/driver`) runs a started system in each copy of a service.
[docs/design.md](docs/design.md) is the accepted design;
[docs/operating.md](docs/operating.md) says how to run it.

## Using it

Two contexts on the memory backend: `orders` takes a direct command, sent with
its origin (who sent it and why), and announces a fact; `totals` takes no
command, hears the fact as a signal of its own, and adds it up. `system.settle` performs the pending work, here the one
delivery; an application runs a `canton/driver` under its supervisor
instead. This is `test/readme_example.gleam`, run by
`test/readme_test.gleam`:

```gleam
import canton.{Accept, Applied, Decider, Reaction, Refuse}
import canton/contract.{Codec, DecodeError}
import canton/memory
import canton/system
import gleam/int
import gleam/option.{Some}
import gleam/string
import gleam/time/timestamp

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
  let decider =
    Decider(
      decide: fn(placed_already: Bool, _at, command: Place) {
        case command.amount > 0, placed_already {
          False, _ -> Refuse(TooSmall)
          True, True -> Accept([], [])
          True, False ->
            Accept([command.amount], [canton.announce(placed(), command.amount)])
        }
      },
      react: canton.no_reaction,
      evolve: fn(_placed, _amount) { True },
    )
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
  canton.context(
    decider:,
    storage: memory.storage(False),
    accepts: inbox,
    signals: contract.nothing(),
    answer: canton.no_answer,
    hears: [],
  )
}

// Totals: hears every order placed, and adds it up in one partition. It
// takes no command: what it hears is its own signal.
pub fn totals() {
  let inbox =
    contract.inbox(
      of: contract.name("totals"),
      commands: contract.nothing(),
      key: fn(_) { contract.partition("all") },
    )
  canton.context(
    decider: Decider(
      decide: fn(_total, _at, _nothing) { Accept([], []) },
      react: fn(_total, _at, amount: Int) { Reaction([amount], []) },
      evolve: fn(total, amount) { total + amount },
    ),
    storage: memory.storage(0),
    accepts: inbox,
    signals: amounts(),
    answer: canton.no_answer,
    hears: [
      canton.on_fact(placed(), fn(amount) {
        Some(#(contract.partition("all"), amount))
      }),
    ],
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

That runs every test on the in-memory backend, and says the Postgres runs were
skipped. To run them on Postgres too, start the private test cluster first,
and stop it after:

```sh
nix develop --command sh -c 'scripts/test-db.sh start && CANTON_REQUIRE_POSTGRES=1 gleam test; s=$?; scripts/test-db.sh stop; exit $s'
```

`CANTON_REQUIRE_POSTGRES=1` makes a missing test database fail the run
instead of skipping the Postgres half.

## The long simulation

The simulation runs each of its five scenarios over 150 seeds with every fault
on. To run more, and to print how many seeds a second each scenario runs:

```sh
CANTON_SEEDS=5000 nix develop --command gleam test
```

`CANTON_SEEDS` reaches those five scenarios only. The reference flow's
simulation in the tests runs 8 seeds, set by `CANTON_FLOW_SEEDS`; its long
sweep runs on its own, with `FIRST` and `SEEDS`:

```sh
FIRST=1 SEEDS=2000 nix develop --command gleam run -m flow_simulate
```

A failing seed prints one line that names the seed and how to run it again;
`simulation.replay` reruns a failure from its trace exactly, and
`simulation.shrink` makes it smaller.

## The bench

With the test cluster running, rough Postgres numbers (turns per second, and
round trips per turn):

```sh
nix develop --command sh -c 'scripts/test-db.sh start && gleam run -m canton_bench; s=$?; scripts/test-db.sh stop; exit $s'
```
