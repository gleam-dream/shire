import cells_check
import clock_check
import delivery_check
import folio
import folio/codec
import folio/data
import folio/error
import gleam/erlang/process
import gleam/io
import gleam/option
import gleam/otp/actor
import invariant_check
import pog

@external(erlang, "folio_test_ffi", "socket")
fn socket() -> String

pub fn connect() -> process.Name(pog.Message) {
  let assert True = socket() != ""
  let name = process.new_name("folio_tests")
  let config =
    pog.default_config(name)
    |> pog.host(socket())
    |> pog.user("folio_test")
    |> pog.database("postgres")
    |> pog.port(5432)
    |> pog.pool_size(12)
  let assert Ok(actor.Started(_, _)) = pog.start(config)
  name
}

pub fn main() -> Nil {
  let pool = connect()
  let ctx = folio.rootless("first")
  let tally = data.table(folio.space(ctx), "tally", codec.text, codec.integer)
  let inc =
    folio.apart(
      ctx,
      "increment",
      codec.text,
      fn(k) { k },
      codec.text,
      codec.integer,
      codec.unit,
    )
  let machine =
    folio.member(
      inc,
      fn(k) {
        use cell <- data.read(data.get(tally, k))
        data.yield(#(option.unwrap(data.value(cell), 0), cell))
      },
      folio.rule(
        fn(n, _, _, _) { folio.Accept(n + 1, 1) },
        fn(n, d) { n + d },
        fn(_, _, _) { [] },
      ),
      fn(cell, v, _) { [data.put(cell, v)] },
    )
  let assert Ok(program) = folio.build(ctx, [data.define(tally)], [machine])
  let assert Ok(s) = folio.postgres(program, pool)
  let assert Ok(#(_, folio.Accepted(1))) = folio.submit(s, "one", inc, "x")
  let assert Ok(s) = folio.postgres(program, pool)
  let assert Ok(#(_, folio.Accepted(1))) = folio.submit(s, "one", inc, "x")
  let assert Ok(#(_, folio.Accepted(2))) = folio.submit(s, "two", inc, "x")
  let assert Ok(folio.Reproduced) = folio.replay(s, "one")
  let assert Ok([#("x", 2)]) = folio.inspect(s, data.all(tally))
  let other =
    data.table(folio.space(ctx), "secondary", codec.integer, codec.text)
  let assert Ok(extended) =
    folio.build(ctx, [data.define(tally), data.define(other)], [machine])
  let assert Ok(upgraded) = folio.postgres(extended, pool)
  let assert Ok([#("x", 2)]) = folio.inspect(upgraded, data.all(tally))
  // The original program declares a subset of the installation.
  let assert Ok(original) = folio.postgres(program, pool)
  let assert Ok([#("x", 2)]) = folio.inspect(original, data.all(tally))
  let replacement =
    data.table(folio.space(ctx), "secondary", codec.text, codec.text)
  let assert Ok(drift) =
    folio.build(ctx, [data.define(tally), data.define(replacement)], [machine])
  let assert Error(error.SchemaChanged) = folio.postgres(drift, pool)
  io.println("PostgreSQL reopen, apply once and replay passed")
  invariant_check.run(pool)
  delivery_check.run(pool)
  cells_check.run(pool)
  clock_check.run(pool)
}
