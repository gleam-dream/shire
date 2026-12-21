import cells_check
import clock_check
import delivery_check
import dropped_check
import folio/codec
import folio/context
import folio/data
import folio/error
import folio/runtime
import folio/storage
import folio/workflow
import gleam/erlang/process
import gleam/io
import gleam/option
import gleam/otp/actor
import installed
import invariant_check
import pog
import port_check
import replay_check

@external(erlang, "folio_test_ffi", "socket")
fn socket() -> String

pub fn connect() -> process.Name(pog.Message) {
  configured(pog.pool_size(_, 12))
}

fn configured(
  configure: fn(pog.Config) -> pog.Config,
) -> process.Name(pog.Message) {
  let assert True = socket() != ""
  let name = process.new_name("folio_tests")
  let config =
    pog.default_config(name)
    |> pog.host(socket())
    |> pog.user("folio_test")
    |> pog.database("postgres")
    |> pog.port(5432)
    |> configure
  let assert Ok(actor.Started(_, _)) = pog.start(config)
  name
}

pub fn main() -> Nil {
  let pool = connect()
  let ctx = context.new("first")
  let #(ctx, tally) = storage.table(ctx, "tally", codec.text, codec.integer)
  let #(ctx, inc) =
    workflow.apart(
      ctx,
      "increment",
      identity: codec.text,
      key: fn(k) { k },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let machine =
    workflow.define(
      inc,
      storage.rows(
        load: fn(k) {
          use cell <- data.read(data.get(tally, k))
          data.yield(#(option.unwrap(data.value(cell), 0), cell))
        },
        project: fn(pair) { #(pair.0, pair.1) },
        save: fn(pair, v, _) { [data.put(pair.1, v)] },
      ),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
      evolve: fn(n, d) { n + d },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(program) =
    ctx
    |> context.workflow(machine)
    |> context.build
  let assert Ok(s) = installed.store(program, pool)
  let assert Ok(#(_, runtime.Accepted(1))) = runtime.submit(s, "one", inc, "x")
  let assert Ok(s) = installed.store(program, pool)
  let assert Ok(#(_, runtime.Accepted(1))) = runtime.submit(s, "one", inc, "x")
  let assert Ok(#(_, runtime.Accepted(2))) = runtime.submit(s, "two", inc, "x")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "one")
  let assert Ok([#("x", 2)]) = runtime.inspect(s, data.all(tally))
  let #(extended, _) =
    storage.table(ctx, "secondary", codec.integer, codec.text)
  let assert Ok(extended) =
    extended
    |> context.workflow(machine)
    |> context.build
  let assert Ok(upgraded) = installed.store(extended, pool)
  let assert Ok([#("x", 2)]) = runtime.inspect(upgraded, data.all(tally))
  // The original definition declares a subset of the installation.
  let assert Ok(original) = installed.store(program, pool)
  let assert Ok([#("x", 2)]) = runtime.inspect(original, data.all(tally))
  let #(drift, _) = storage.table(ctx, "secondary", codec.text, codec.text)
  let assert Ok(drift) =
    drift
    |> context.workflow(machine)
    |> context.build
  let assert Error(error.SchemaChanged) = runtime.migrate(drift, pool)
  io.println("PostgreSQL reopen, apply once and replay passed")
  invariant_check.run(pool)
  delivery_check.run(pool)
  cells_check.run(pool)
  clock_check.run(pool)
  replay_check.run(pool)
  dropped_check.run(pool)
  port_check.run(pool, configured)
}
