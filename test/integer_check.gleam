//// Integers that a column does not hold, run by `postgres_check`. The driver
//// drops the bits that do not fit, so a number past `bigint` was stored as
//// another one. Shire makes it refuse such a number, for every pool that
//// starts after Shire, and `runtime.open` refuses a pool that does not.

import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import installed
import pog
import shire/codec
import shire/context
import shire/error
import shire/internal/meter
import shire/internal/moment
import shire/internal/protocol.{Schema}
import shire/internal/queries/sql as queries
import shire/internal/sql
import shire/port
import shire/runtime.{Accepted}
import shire/workflow

/// Run this while the driver's setting holds these modules, and no other.
@external(erlang, "shire_test_claims", "with_modules")
fn with_modules(modules: List(String), work: fn() -> a) -> a

@external(erlang, "shire_test_claims", "claim")
fn claim(send: String) -> a

@external(erlang, "shire_integers", "install")
fn install() -> a

type Pool =
  process.Name(pog.Message)

/// An integer type and the most it holds.
const kinds = [
  #("int8", 9_223_372_036_854_775_807),
  #("int4", 2_147_483_647),
  #("int2", 32_767),
]

pub fn run(
  look: Pool,
  connect: fn(fn(pog.Config) -> pog.Config) -> Pool,
) -> Nil {
  installed.new(look, "integers", 1, [
    "CREATE TABLE integers.kept (id bigserial, int8 int8, int4 int4, int2 int2, int8s int8[], int4s int4[], int2s int2[])",
    "CREATE TABLE integers.marks (at bigint PRIMARY KEY)",
  ])
  // One connection: what a refusal spoils, the next statement meets.
  let pool = connected(connect)
  // The driver as it comes.
  let bare = as_driven(connect, [])
  list.each(kinds, fn(kind) {
    ends(pool, bare, kind)
    past(pool, kind)
  })
  io.println(
    "postgres: both ends of int8, int4 and int2 were stored as before, and one past each was refused, alone, in an array and beside a null",
  )
  shires_own(pool)
  io.println(
    "postgres: a deadline and a time of Shire's kept 2^63-1 exactly and refused 2^63",
  )
  opened(pool, bare, connect)
  io.println(
    "postgres: open refused a pool without the check, or with another module in its place, and took one with a module beside it",
  )
}

/// A pool of one that has read the driver's setting. It does so by itself,
/// after `pog.start` returned.
fn connected(connect: fn(fn(pog.Config) -> pog.Config) -> Pool) -> Pool {
  let pool = connect(pog.pool_size(_, 1))
  let assert 1 = installed.number(pool, "SELECT 1")
  pool
}

/// A pool that connected while the setting held these modules.
fn as_driven(
  connect: fn(fn(pog.Config) -> pog.Config) -> Pool,
  modules: List(String),
) -> Pool {
  use <- with_modules(modules)
  connected(connect)
}

/// Store a value and give the row's bytes as text.
fn keep(
  pool: Pool,
  column: String,
  value: pog.Value,
) -> Result(Option(String), pog.QueryError) {
  let kept =
    pog.query(
      "INSERT INTO integers.kept ("
      <> column
      <> ") VALUES ($1) RETURNING encode("
      <> case string.ends_with(column, "s") {
        True -> "array_send"
        False -> column <> "send"
      }
      <> "("
      <> column
      <> "), 'hex')",
    )
    |> pog.parameter(value)
    |> pog.returning(d.at([0], d.optional(d.string)))
    |> pog.execute(pog.named_connection(pool))
  case kept {
    Ok(pog.Returned(_, [stored])) -> Ok(stored)
    Ok(other) -> panic as string.inspect(other)
    Error(e) -> Error(e)
  }
}

fn ends(pool: Pool, bare: Pool, kind: #(String, Int)) -> Nil {
  let #(name, most) = kind
  let least = -most - 1
  list.each([least, least + 1, -1, 0, 1, most - 1, most], fn(n) {
    let label = name <> " " <> int.to_string(n)
    let assert Ok(Some(stored)) = keep(pool, name, pog.int(n)) as label
    let assert True = Ok(Some(stored)) == keep(bare, name, pog.int(n)) as label
    // PostgreSQL's own reading of the number, and the driver's.
    let assert Ok(pog.Returned(_, [#(text, back)])) =
      pog.query(
        "SELECT "
        <> name
        <> "::text, "
        <> name
        <> " FROM integers.kept ORDER BY id DESC LIMIT 1",
      )
      |> pog.returning({
        use text <- d.field(0, d.string)
        use back <- d.field(1, d.int)
        d.success(#(text, back))
      })
      |> pog.execute(pog.named_connection(pool))
      as label
    let assert True = text == int.to_string(n) && back == n as label
  })
  let several =
    pog.array(pog.nullable(pog.int, _), [Some(least), None, Some(most)])
  let assert Ok(Some(stored)) = keep(pool, name <> "s", several)
  let assert True = Ok(Some(stored)) == keep(bare, name <> "s", several)
  let assert Ok(None) = keep(pool, name, pog.null())
  let assert Ok(None) = keep(pool, name <> "s", pog.null())
  Nil
}

/// One past each end is refused and stores nothing, and the same connection
/// goes on.
fn past(pool: Pool, kind: #(String, Int)) -> Nil {
  let #(name, most) = kind
  let rows = "SELECT count(*) FROM integers.kept"
  let before = installed.number(pool, rows)
  use n <- list.each([most + 1, -most - 2, 2 * most + 5])
  let label = name <> " " <> int.to_string(n)
  use #(column, value) <- list.each([
    #(name, pog.int(n)),
    #(name, pog.nullable(pog.int, Some(n))),
    #(name <> "s", pog.array(pog.int, [1, n])),
    #(name <> "s", pog.array(pog.nullable(pog.int, _), [None, Some(n)])),
  ])
  let found = keep(pool, column, value)
  let assert Error(pog.UnexpectedArgumentType(..)) = found
    as { label <> ": " <> string.inspect(found) }
  let assert True = installed.number(pool, rows) == before as label
}

/// `mark` arms itself for the time it is given.
fn marking(revision: Int) {
  let ctx = context.new("integers") |> context.revision(revision)
  let #(ctx, mark) =
    workflow.apart(
      ctx,
      "mark",
      identity: codec.text,
      command: codec.integer,
      key: fn(_) { "one" },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, next) = workflow.deadline(ctx, "next", of: mark, to: mark)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        mark,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) {
          [workflow.arm(next, 0, due: moment.timestamp(s.command))]
        },
      ),
    )
    |> context.build
  #(definition, mark)
}

fn shires_own(pool: Pool) -> Nil {
  let #(definition, mark) = marking(1)
  let s = installed.open(definition, pool)
  let most = 9_223_372_036_854_775_807
  let assert Ok(#(_, Accepted(Nil))) = runtime.submit(s, "most", mark, most)
  let pending = "SELECT due FROM integers.shire_pending"
  let assert True = installed.number(pool, pending) == most
  let assert Error(error.Invalid("due time of deadline next of mark")) =
    runtime.submit(s, "past", mark, most + 1)
  let assert True = installed.number(pool, pending) == most
  // Behind the bounds of Shire's own functions: its statements take the same
  // refusal, and no number that is not the one they were given.
  let schema = Schema("integers", [], 1)
  let call = fn() {
    sql.call(
      pog.named_connection(pool),
      schema,
      sql.within(10_000),
      meter.new(False),
    )
  }
  let postponed = fn(at) {
    use tx <- sql.serial(call())
    sql.count(tx, queries.postpone(_, "nothing", at, "why"))
  }
  let assert Ok(0) = postponed(most)
  let assert Error(error.Internal("query parameters")) = postponed(most + 1)
  let queued = fn(id, due) {
    use tx <- sql.serial(call())
    sql.count(tx, queries.queue(_, id, due, "mark", "0", [], [], 0, 0))
  }
  let assert Error(error.Internal("query parameters")) =
    queued("past", most + 1)
  let assert Error(error.Internal("query parameters")) =
    queued("past", -most - 2)
  let assert 1 =
    installed.number(pool, "SELECT count(*) FROM integers.shire_pending")
  // A revision that its column does not hold.
  let #(late, _) = marking(2_147_483_648)
  let assert Error(error.SchemaChanged) = runtime.open(late, pool)
  Nil
}

const refused =
  "this pool does not refuse an integer that its column cannot hold: start it after the application shire, and leave int8, int4 and int2 to shire_integers in the setting `modules` of pg_types"

fn opened(
  pool: Pool,
  bare: Pool,
  connect: fn(fn(pog.Config) -> pog.Config) -> Pool,
) -> Nil {
  let #(definition, _) = marking(1)
  let assert Error(error.Internal(reason)) = runtime.open(definition, bare)
  let assert True = reason == refused
  // The refusal leaves the pool as it was.
  let assert Error(error.Internal(_)) = runtime.open(definition, bare)
  let assert 1 = installed.number(bare, "SELECT 1")
  let assert Ok(_) = runtime.open(definition, pool)
  // Another module that takes one of the types after Shire.
  list.each(kinds, fn(kind) {
    claim(kind.0 <> "send")
    let taken = as_driven(connect, ["shire_integers", "shire_test_claims"])
    let found = runtime.open(definition, taken)
    let assert True = found == Error(error.Internal(refused)) as kind.0
    // Shire's own module after it takes the type back.
    let kept = as_driven(connect, ["shire_test_claims", "shire_integers"])
    let assert Ok(_) = runtime.open(definition, kept) as kind.0
  })
  // A module for another type was there first, and Shire goes behind it, once.
  let beside = {
    use <- with_modules(["shire_test_types"])
    install()
    install()
    connected(connect)
  }
  let assert Ok(_) = runtime.open(definition, beside)
  let assert Ok(pog.Returned(_, [4_294_967_298])) =
    pog.query("SELECT $1::pg_lsn WHERE $1 = '1/2'::pg_lsn")
    |> pog.parameter(pog.int(4_294_967_298))
    |> pog.returning(d.at([0], d.int))
    |> pog.execute(pog.named_connection(beside))
  Nil
}
