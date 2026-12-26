//// Every check that needs PostgreSQL, on the disposable cluster that
//// `scripts/check` starts. Each makes its own schema.

import clock_check
import conformance_check
import constraint_check
import copy_check
import crew_check
import crowded_check
import delivery_check
import driver_check
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/io
import gleam/option
import gleam/result
import held_check
import idle_check
import installed
import integer_check
import lines_check
import link_check
import pog
import port_check
import read_check
import replay_check
import shire/codec
import shire/context
import shire/error
import shire/port.{type Postgres}
import shire/runtime.{Accepted}
import shire/workflow
import slot_check
import statements_check
import telemetry_check
import unread_check

pub fn main() -> Nil {
  let configured = installed.connect("postgres", _)
  let pool = configured(pog.pool_size(_, 12))
  driver_check.run(pool)
  reopened(pool)
  crew_check.run(pool)
  delivery_check.run(pool)
  lines_check.run(pool)
  clock_check.run(pool)
  replay_check.run(pool)
  unread_check.run(pool)
  read_check.run(pool, configured)
  crowded_check.run(pool, configured)
  idle_check.run(pool)
  slot_check.run(pool)
  statements_check.run(pool)
  held_check.run(pool)
  telemetry_check.run(pool)
  integer_check.run(pool, configured)
  link_check.run(pool, configured)
  // After `link_check`, whose `asker` it uses.
  constraint_check.run(pool)
  copy_check.run(pool)
  port_check.run(pool, configured)
  conformance_check.run(pool)
}

/// How often a word was counted.
fn counts() -> port.Port(Postgres, String, Int, Nil, Int) {
  port.postgres(
    load: fn(db, word) {
      use n <- result.map(
        port.optional(db, fn(db) {
          pog.query("SELECT n FROM first.counts WHERE word = $1")
          |> pog.parameter(pog.text(word))
          |> pog.returning(d.at([0], d.int))
          |> pog.execute(db)
        }),
      )
      #(option.unwrap(n, 0), Nil)
    },
    save: fn(db, s) {
      use db <- port.wrote(db, rows: 1)
      pog.query(
        "INSERT INTO first.counts (word, n) VALUES ($1, $2) ON CONFLICT (word) DO UPDATE SET n = excluded.n",
      )
      |> pog.parameter(pog.text(s.command))
      |> pog.parameter(pog.int(s.after))
      |> pog.execute(db)
    },
  )
}

fn counting(
  ctx: context.Builder(r, mode),
  name: String,
  answer: codec.Codec(Int),
) {
  workflow.apart(
    ctx,
    name,
    identity: codec.text,
    command: codec.text,
    key: fn(k) { k },
    answer:,
    refusal: codec.unit,
  )
}

fn counted(address: workflow.Address(String, Int, Nil)) {
  workflow.define(
    address,
    counts() |> port.recorded(state: codec.integer, facts: codec.unit),
    decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
    evolve: fn(n, d) { n + d },
    react: fn(_, _) { [] },
  )
}

fn reopened(pool: process.Name(pog.Message)) -> Nil {
  installed.new(pool, "first", 1, [
    "CREATE TABLE first.counts (word text PRIMARY KEY, n bigint NOT NULL)",
  ])
  let ctx = context.new("first") |> context.revision(1)
  let #(one, inc) = counting(ctx, "increment", codec.integer)
  let assert Ok(program) =
    one |> context.workflow(counted(inc)) |> context.build
  let s = runtime.checked(installed.open(program, pool))
  let assert Ok(#(_, Accepted(1))) = runtime.submit(s, "one", inc, "x")
  // Another handle answers from the receipt and goes on from the stored row.
  let s = runtime.checked(installed.open(program, pool))
  let assert Ok(#(_, Accepted(1))) = runtime.submit(s, "one", inc, "x")
  let assert Ok(#(_, Accepted(2))) = runtime.submit(s, "two", inc, "x")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "one")
  let assert 2 = installed.number(pool, "SELECT n FROM first.counts")
  // A new workflow over the tables that are there needs no release, and the
  // definition without it still opens and serves beside it.
  let #(two, again) = counting(one, "again", codec.integer)
  let assert Ok(extended) =
    two
    |> context.workflow(counted(inc))
    |> context.workflow(counted(again))
    |> context.build
  let wider = runtime.checked(installed.open(extended, pool))
  let assert Ok(#(_, Accepted(3))) = runtime.submit(wider, "three", again, "x")
  let s = runtime.checked(installed.open(program, pool))
  let assert Ok(#(_, Accepted(4))) = runtime.submit(s, "four", inc, "x")
  // Another format at the same revision is a release without its number.
  let doubled =
    codec.custom(format: "doubled", encode: fn(_) { "" }, decode: fn(_) {
      Error(Nil)
    })
  let #(other, changed) = counting(ctx, "increment", doubled)
  let assert Ok(drift) =
    other |> context.workflow(counted(changed)) |> context.build
  let assert Error(error.SchemaChanged) = runtime.open(drift, pool)
  io.println("PostgreSQL reopen, apply once and replay passed")
}
