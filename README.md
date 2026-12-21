# Folio

Folio is a Gleam library for the BEAM. Several machines can update the same facts in one PostgreSQL schema. A turn handles one command. Its decision, changed rows, receipt, outgoing work and deadlines commit together.

**Start with your own Gleam type.** A rule sees ordinary state and facts. A mapping reconstructs them and translates changes into the context's storage operations. The [mapping guide](MAPPINGS.md) runs the same billing decisions over a native Gleam model, normalized PostgreSQL tables and one JSON document per customer.

For relational writes, reading a point gives you an opaque `Cell(value)`, including when the row is absent. The store checks that every edit came from the current turn. A range query gives facts only. The library supports named text, bigint and boolean fields in addition to simple key/value tables.

## Try it

From the package directory, run `cd examples && gleam run -m quickstart`. The examples are a separate consumer of the public API. To use the library locally add `folio = { path = "../folio" }` under `[dependencies]` in a sibling project's `gleam.toml`.

The following complete program submits the same command twice. The stock count stays at one.

```gleam
import folio
import folio/codec
import folio/data

pub fn main() -> Nil {
  let ctx = folio.rooted("warehouse", codec.text)
  let stock = data.table(folio.space(ctx), "stock", codec.text, codec.integer)
  let receive =
    folio.at(
      ctx,
      "receive",
      fn(sku) { sku },
      codec.text,
      codec.integer,
      codec.unit,
    )
  let rule =
    folio.rule(
      decide: fn(n, _, _, _) { folio.Accept(n + 1, 1) },
      evolve: fn(n, delta) { n + delta },
      react: fn(_, _, _) { [] },
    )
  let machine =
    folio.single(receive, data.get(stock, _), initial: 0, rule: rule)
  let assert Ok(program) = folio.build(ctx, [data.define(stock)], [machine])
  let first = folio.memory(program)
  let assert Ok(#(next, folio.Accepted(1))) =
    folio.submit(first, "id", 1, receive, "shoe")
  let assert Ok(#(last, folio.Accepted(1))) =
    folio.submit(next, "id", 2, receive, "shoe")
  let assert Ok([#("shoe", 1)]) = folio.inspect(last, data.all(stock))
  Nil
}
```

For PostgreSQL, start a supervised Pog pool and replace `folio.memory(program)` with the value returned by `folio.postgres(program, pool_name)`. Pass the registered name, keeping ownership and supervision of the pool in the application. Opening the store installs compatible additions in the named schema. See `examples/src/check.gleam` for test wiring. Use a dedicated schema, a trusted database role and UTF-8.

Thread the returned store through calls on both backends. In memory it is an immutable snapshot. A previous snapshot is an independent branch. On PostgreSQL the handle refers to the same durable database. The assertions above keep the example short. A service should handle the outcomes and faults below.

## Pick a machine shape

- Use `projected` with `mapping.whole()` or `mapping.native` for a native in-memory context. Compose larger models with `mapping.focus`.
- Use `mapped` with `mapping.rows` to decompose a model across relations or `mapping.document` to adapt a native projection to a keyed value.

- Use `single` when one value evolves from an initial state.
- Use `machine` when a rule needs several rows, a read-only projection, or a variable set of facts. The loader composes `Read` values. The projection gives plain state and facts to the rule. Persistence sees the original cells, evolved state and change.
- Use `member` if the loader already returns a state and facts pair. Prefer `machine` to keep storage details entirely out of the decision.

For example, a transfer can compose two reads in one load. The context can keep the table private and pass this function to machines that may transfer funds.

```gleam
fn legs(balances: data.Table(String, Int), from: String, to: String) {
  use debit <- data.read(data.get(balances, from))
  use credit <- data.read(data.get(balances, to))
  data.yield(#(debit, credit))
}
```

Use `data.reader(table)` for callers allowed to see a value without receiving a writable cell. Use `data.all(data.within(groups, key))` for the entire indexed group, including an empty group. Bound group sizes in the domain. Use `data.protect` only for an existing fact that another transaction must leave unchanged through commit.

A rule has three functions. `decide(state, facts, command, now)` returns `Accept(answer, change)`, `Owe(change)` or `Refuse(reason)`. Only the first two call `evolve(state, change)` followed by `react(next, change, now)`. Call `folio.evaluate` to run these functions directly. It computes a proposal. The store still validates writes and constraints.

## Handle outcomes

| Result from submit | What the caller should do |
| --- | --- |
| `Ok(#(store, Accepted(answer)))` | Return the answer. |
| `Ok(#(store, Owed))` | Report that the obligation was recorded. Model its settlement as domain work. |
| `Ok(#(store, Refused(reason)))` or `ReferenceViolation(table)` | Return the durable refusal. A new business attempt needs a new ID. |
| `Error(Busy)` | Back off and redeliver the same message. Bound the caller's own retry budget. |
| `Error(Uncertain)` | A commit acknowledgement may have been lost. Reconcile by submitting the identical envelope under the original ID. |
| `Error(ReusedId)` | Investigate an ID collision. Never change the original command on retry. |
| Other faults | Inspect the named resource or SQL error. Keep the request unacknowledged pending repair. |

IDs are scoped to a context. The destination, canonical command and derived identity must agree. A duplicate with a later time returns the original result. Supply logical time as nonnegative signed 64-bit ticks in one application-defined unit. Keep time stable across retries if the original decision time matters. Encoded IDs, keys, group keys and slot names have a 512-byte limit. Use stable, reversible codecs and distinct format names.

## Deliver work

Only committed work is visible. A host process calls `folio.pump(store, now, limit, cursor)` periodically, starting with `None`. Carry forward the returned store and cursor, inspect every `Deferred` item, and restart from `None` at the end of a scan. Choose a page size from 1 to 1,000. Each delivery commits independently. The lower-level `ready` and `deliver` functions allow custom scheduling. Re-fetch tickets when reopening a store.

`send` queues a typed command. `arm` replaces a named deadline for the originating machine instance. `disarm` cancels it. An already fetched ticket can become obsolete. A deadline already processed has its own receipt. Concurrent workers may try the same ticket. No background process is started for you.

Use durable intents and stable destination IDs across contexts. A call to another system needs an idempotent receiver or reconciliation. The payout example demonstrates the crash window between destination commit and sender acknowledgement.

## Learn by scenario

| Source in examples/src | Question answered |
| --- | --- |
| `billing.gleam` | How can different machines share one ADT, two relational tables or a customer document? |
| `booking.gleam` | How do root, compound and independent identities share availability, renew deadlines and emit notices? |
| `bank.gleam` | How do two machines update the same balances and enforce a unique alias? |
| `links.gleam` | What if two references fail during delivery, or are written before their parent? |
| `roster.gleam` | Can concurrent departures leave nobody on duty? |
| `payout.gleam` | What if the receiver commits and the reply disappears? |
| `faults.gleam`, `network.gleam`, `stress.gleam` | How do we force races, kill workers and sessions, and measure unrelated work? |

Use `folio.audit` to inspect input and recorded facts. Use `folio.replay` or `replay_delivery` to compare the current rule to the recorded proposal. A database refusal returns `ConstraintDecision`. Replay never issues the proposed writes. For controlled time, lost replies and duplicate deliveries use `folio/simulation` with a memory store.

## Verify locally

Run `gleam test` for the fast suite, `gleam docs build` for API documentation and `./scripts/check` for the full gate. The gate needs a non-root user, Bash, Gleam, OTP, rebar3 and PostgreSQL server utilities. It uses a pinned Nix shell if the tools are missing. It creates and cleans up a temporary socket-only database, including tests that intentionally terminate sessions in that database. No configured application database is needed.

See DESIGN.md for guarantees and limits, and RESULTS.md for the reproducible workloads and timings.
