//// How many statements a turn sends, and how each kind of transaction begins and
//// ends. A statement is a round trip to the server, which a turn over a network
//// pays for one by one while it holds its place and its connection. So one more
//// has to be meant. `postgres_check` runs it, and `scripts/planted` runs
//// scenarios by name.

import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import installed
import pog
import shire/codec
import shire/context
import shire/error
import shire/internal/meter
import shire/internal/protocol as p
import shire/internal/sql
import shire/port
import shire/runtime.{Accepted}
import shire/workflow

/// The start of each statement that this process sends to the driver meanwhile.
@external(erlang, "shire_test_ffi", "statements")
fn statements(work: fn() -> a) -> #(a, List(String))

@external(erlang, "shire_test_ffi", "scenario")
fn scenario() -> String

@external(erlang, "shire_poller", "protect")
fn protect(work: fn() -> a) -> Result(a, Nil)

const scenarios = [
  #("spoken", spoken),
  #("isolated", isolated),
  #("undone", undone),
  #("refused", refused),
]

pub fn main() -> Nil {
  let pool = installed.connect("postgres", pog.pool_size(_, 1))
  let only = scenario()
  use #(name, scenario) <- list.each(scenarios)
  case only == "" || only == name {
    True -> scenario(pool)
    False -> Nil
  }
}

pub fn run(name: process.Name(pog.Message)) -> Nil {
  list.each(scenarios, fn(scenario) { scenario.1(name) })
}

fn spoken(name: process.Name(pog.Message)) -> Nil {
  installed.new(name, "spoken", 1, [])
  let ctx = context.new("spoken") |> context.revision(1)
  let #(ctx, note) =
    workflow.apart(
      ctx,
      "note",
      identity: codec.text,
      command: codec.text,
      key: fn(n) { n },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let rules =
    workflow.define(
      note,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(_, _) { [] },
    )
  let assert Ok(definition) = ctx |> context.workflow(rules) |> context.build
  let store = installed.open(definition, name)
  let submit = fn(id) { runtime.submit(store, id, note, id) }
  // The driver asks once what a statement takes.
  let assert Ok(#(_, Accepted(Nil))) = submit("first")
  let #(outcome, sent) = statements(fn() { submit("second") })
  let assert Ok(#(_, Accepted(Nil))) = outcome
  // The transaction, its limits, the release with the receipt, the claim, the
  // new receipt, and the end.
  let assert [begin, _limits, _fence, _claim, _receipt, "COMMIT"] = sent
    as string.inspect(sent)
  let assert "BEGIN ISOLATION LEVEL SERIALIZABLE, READ WRITE" = begin
  // A repeat reads the receipt and writes nothing.
  let #(outcome, again) = statements(fn() { submit("second") })
  let assert Ok(#(_, Accepted(Nil))) = outcome
  let assert 4 = list.length(again) as string.inspect(again)
  io.println(
    "postgres: a turn without a port sent "
    <> int.to_string(list.length(sent))
    <> " statements, and its repeat "
    <> int.to_string(list.length(again)),
  )
}

/// A call of a context that has no workflow.
fn calls(
  name: process.Name(pog.Message),
  context: String,
  tables: List(String),
) -> fn() -> sql.Call {
  installed.new(name, context, 1, tables)
  installed.execute(
    name,
    "INSERT INTO " <> context <> ".shire_deployment VALUES (true, 'here')",
  )
  fn() {
    sql.call(
      pog.named_connection(name),
      p.Schema(context, [], 1),
      sql.within(10_000),
      meter.new(False),
    )
  }
}

/// PostgreSQL takes a weaker level without a word, and only a race would show
/// it. So each kind of transaction is looked at.
fn isolated(name: process.Name(pog.Message)) -> Nil {
  let call = calls(name, "isolated", [])
  let begins = fn(level, work) {
    let assert #(Ok(Nil), [begin, ..]) = statements(work)
    let assert True = begin == "BEGIN ISOLATION LEVEL " <> level
      as { begin <> " is not " <> level }
    Nil
  }
  let nothing = fn(_) { Ok(Nil) }
  begins("SERIALIZABLE, READ WRITE", fn() { sql.serial(call(), nothing) })
  begins("SERIALIZABLE, READ WRITE", fn() {
    sql.importing(call(), fn(_, _) { Ok(Nil) })
  })
  begins("SERIALIZABLE, READ WRITE", fn() { sql.after_imports(call()) })
  begins("SERIALIZABLE, READ ONLY", fn() { sql.snapshot(call(), nothing) })
  begins("REPEATABLE READ, READ WRITE", fn() { sql.aside(call(), nothing) })
  begins("REPEATABLE READ, READ ONLY", fn() {
    let assert Ok(#(_, [])) = sql.survey(call(), fn(_) { Ok([]) })
    Ok(Nil)
  })
  io.println("postgres: each kind of transaction began at its isolation level")
}

/// The connection goes back to the pool, so nothing may be open on it.
fn undone(name: process.Name(pog.Message)) -> Nil {
  let call = calls(name, "undone", [])
  let #(fault, sent) =
    statements(fn() {
      sql.serial(call(), fn(_) { Error(error.Invalid("given back")) })
    })
  let assert Error(error.Invalid("given back")) = fault
  let assert Ok("ROLLBACK") = list.last(sent) as "after a fault"
  let #(raised, sent) =
    statements(fn() {
      protect(fn() { sql.serial(call(), fn(_) { panic as "raised" }) })
    })
  let assert Error(Nil) = raised
  let assert Ok("ROLLBACK") = list.last(sent) as "after an exception"
  io.println(
    "postgres: a transaction was rolled back after a fault and after an exception",
  )
}

/// What only COMMIT refuses is no success.
fn refused(name: process.Name(pog.Message)) -> Nil {
  let call =
    calls(name, "refused", [
      "CREATE TABLE refused.once (n integer CONSTRAINT one_each UNIQUE DEFERRABLE INITIALLY DEFERRED)",
    ])
  let assert Error(error.Constraint("one_each")) =
    sql.serial(call(), fn(tx) {
      let insert = pog.query("INSERT INTO refused.once VALUES (1), (1)")
      let assert Ok(_) = pog.execute(insert, sql.connection(tx))
      Ok(Nil)
    })
  let assert 0 = installed.number(name, "SELECT count(*) FROM refused.once")
  io.println("postgres: what COMMIT refused was told as refused")
}
