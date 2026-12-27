# Shire

**Write a workflow as pure Gleam functions. Commit each decision in one
PostgreSQL transaction.** Shire runs on the BEAM and supports a second,
in-memory implementation for tests and simulation.

[Build a workflow](TUTORIAL.md) · [Architecture](DESIGN.md) · [API](SURFACE.md) · [Examples](examples/README.md) · [Operations](OPERATIONS.md)

Suppose two people issue invoices against a customer’s last 100 units of credit.
Each invoice costs 100. Both requests can read the same open total and
write different rows.
The [ledger](consumers/ledger/FRICTION.md#the-credit-limit) loads the total
inside each **turn**, the transaction for one message. If both decisions
cannot stand in a serial order, one transaction retries on fresh data.
The second request can then record a business refusal. Retrying with the
same ID and input returns that refusal while the receipt exists, even
after someone pays an invoice.

A workflow can take days. Each turn ends before the workflow waits for a
reply or a deadline. A worker delivers the next message after commit.

> **Before 1.0** · [Apache 2.0](LICENSE) · [Release readiness](RELEASE.md)
>
> This version replaces the earlier API and schema. Start with a fresh
> database. There is no upgrade from the earlier implementation.

## How the pieces fit

| Part | Responsibility |
| --- | --- |
| **Context** | Your application groups workflows, shared rules, a PostgreSQL schema and its migration history. |
| **Workflow** | A typed address selects the workflow. The command supplies its instance key. `decide` chooses an outcome, `evolve` computes the new state and `react` describes follow-up work. |
| **Port** | Your `load` maps the records a command needs into typed state and facts. Your `save` persists the change. Several ports can use the same rows. |
| **Runtime** | Shire coordinates instances, transactions and retries. A turn commits the writes, receipt, queued messages and deadlines together. A worker delivers committed work. |

**Shire trusts the SQL in your ports.** Every writer must follow the shared
rule or the database must enforce it. A transaction cannot protect a fact
the application omitted. External receivers can be called repeatedly and
must deduplicate by delivery ID. See [what Shire can check](DESIGN.md#where-safety-comes-from).

## Run a workflow in memory

From a checkout, with Gleam 1.19 or later, Erlang/OTP and rebar3 on PATH,
run the [warehouse example](examples/src/quickstart.gleam).

```sh
cd examples
gleam run -m quickstart
```

The warehouse receives one shoe. The caller retries the same request.
Both submissions return a count of one. The last assertion checks the stock
itself. The program exits silently on success and needs no database.

```gleam
import gleam/dict.{type Dict}
import gleam/result
import shire/codec
import shire/context
import shire/port
import shire/runtime
import shire/workflow

pub fn main() -> Nil {
  let ctx = context.rooted("warehouse", codec.text)
  let #(ctx, receive) =
    workflow.at(
      ctx,
      "receive",
      command: codec.text,
      key: fn(sku) { sku },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let receiving =
    workflow.define(
      receive,
      port.memory(
        load: fn(stock: Dict(String, Int), sku) {
          #(dict.get(stock, sku) |> result.unwrap(0), Nil)
        },
        save: fn(stock, s) { dict.insert(stock, s.command, s.after) },
      ),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
      evolve: fn(n, delta) { n + delta },
      react: fn(_, _) { [] },
    )
  let assert Ok(program) = ctx |> context.workflow(receiving) |> context.build
  let first = runtime.checked(runtime.memory(program, dict.new()))
  let assert Ok(#(next, runtime.Accepted(1))) =
    runtime.submit(first, "id", receive, "shoe")
  let assert Ok(#(last, runtime.Accepted(1))) =
    runtime.submit(next, "id", receive, "shoe")
  let assert True = runtime.data(last) == dict.from_list([#("shoe", 1)])
  Nil
}
```

`"shoe"` identifies the instance. `"id"` identifies this request to
receive stock. To receive another shoe, submit a **new** message ID. In memory,
pass the returned store to the next call. A service opens a PostgreSQL
store over its own connection pool.

The dictionary is the warehouse's choice. The [lending tutorial](TUTORIAL.md)
uses a custom state type, a membership query, a foreign key and a deadline.
It runs one workflow definition with two different ports.

## Install

There is no Hex package yet. Use a Git or a path dependency in `gleam.toml`:

```toml
[dependencies]
shire = { git = "https://github.com/gleam-dream/shire.git", ref = "<commit>" }
# or: shire = { path = "../shire" }
gleam_time = ">= 1.12.0 and < 2.0.0"  # `Timestamp` and `Duration`
pog = ">= 4.1.0 and < 4.2.0"          # the driver: the pool, and the generated queries
gleam_erlang = ">= 1.3.0 and < 2.0.0" # the pool's name
gleam_otp = ">= 1.3.0 and < 2.0.0"    # the supervisor of the pool and the worker

[dev-dependencies]
cigogne = "5.0.6"   # applies the migrations
squirrel = "4.7.0"  # generates the queries' code
```

Replace `<commit>` with a commit SHA from this implementation.
PostgreSQL is required for durable operation. The tests use Gleam
1.19.2, OTP 29 and PostgreSQL 17.11.

## Choose a guide

| I want to… | Start here |
| --- | --- |
| Understand isolation, delivery, ownership and failure boundaries | [Architecture and guarantees](DESIGN.md) |
| Build a context from scratch | [Lending tutorial](TUTORIAL.md) and [runnable examples](examples/README.md) |
| Map typed state to tables or enforce a shared invariant | [Storage and shared rules](STORAGE.md) |
| Find a function, type or module | [Public API](SURFACE.md) |
| Test a workflow across time and retries | [Simulation](STORAGE.md#a-simulation) and [store conformance](STORAGE.md#one-list-of-commands-both-stores) |
| Run, upgrade or recover a service | [Operations](OPERATIONS.md) and [case desk pilot](pilot/README.md) |
| Evaluate the evidence | [Failures](FAILURES.md), [measurements](RESULTS.md) and [remaining work](RELEASE.md) |
| Contribute or report a problem | [Open proposals](PROPOSALS.md) and [security policy](SECURITY.md) |

## Work on Shire

`gleam test` runs the unit tests. Run the commands below from the
repository root. The database checks use temporary PostgreSQL clusters.
Use a non-root account with Git, Bash, Gleam, Erlang/OTP, rebar3 and
PostgreSQL server tools. With Nix, `nix develop` supplies the project tools.

| Script | Does |
| --- | --- |
| `scripts/check` | The whole gate, several parts at a time. `scripts/check <part>` runs one alone, and `scripts/check 2/4` the share of the second of four machines, as CI does. Without the tools it runs itself again in a pinned Nix shell. |
| `scripts/qualify` | The gate, with what an event, an order and owed replies cost, and 100,000 simulated schedules |
| `scripts/bench <module>` | One example module on its own cluster, for measurements |
| `scripts/hosts` | Nodes that are killed, cut off or replaced, wrong clocks, and a failover, in containers of one machine. It needs Docker, and names an image that is missing. `--processes` needs no Docker. The gate only compiles it |
| `benchmarks/run` | Shire beside Commanded and SQL by hand, in containers of one machine: [what it found](benchmarks/README.md). It needs Docker, and is no part of the gate |
| `scripts/generate <project>` | Writes the Gleam code of a project's SQL files |
| `scripts/docs` | Builds the HTML API reference with guide links pinned to the current commit |
| `scripts/excerpts` | Compares the code in these documents with its sources |
| `scripts/templates` | Compares the migration files Shire writes with those of the last release |
| `scripts/packaged <archive>` | Uses a source archive from an application outside the repository |
