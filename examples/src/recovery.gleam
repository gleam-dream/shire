//// Run in separate VMs against a source database and its restored copy.

import check
import folio
import folio/codec
import folio/data
import folio/error
import folio/runtime
import gleam/erlang/process
import gleam/io
import gleam/option
import pog
import timing

@external(erlang, "check_ffi", "role")
fn role() -> String

fn app(command: codec.Codec(c), key: fn(c) -> String) {
  let ctx = folio.rooted("recovery", codec.text)
  let values =
    data.table(folio.space(ctx), "aggregate", codec.text, codec.integer)
  let record = folio.at(ctx, "record", key, command, codec.integer, codec.unit)
  let schedule = folio.at(ctx, "schedule", key, command, codec.unit, codec.unit)
  let m =
    folio.single(
      record,
      fn(c) { data.get(values, key(c)) },
      0,
      folio.rule(
        fn(n, _, _, _) { folio.Accept(n + 1, 1) },
        fn(n, d) { n + d },
        fn(_, _, _) { [] },
      ),
    )
  let producer =
    folio.member(
      schedule,
      fn(_) { data.yield(#(Nil, Nil)) },
      folio.rule(
        fn(_, _, c, _) { folio.Accept(Nil, c) },
        fn(_, _) { Nil },
        fn(_, c, t) { [folio.arm("later", t + 10, record, c)] },
      ),
      fn(_, _, _) { [] },
    )
  let assert Ok(p) = folio.build(ctx, [data.define(values)], [m, producer])
  #(p, record, schedule, values)
}

fn seed(pool: process.Name(pog.Message)) {
  let #(p, record, schedule, _) =
    app(codec.initial("booking", codec.text), fn(x) { x })
  let assert Ok(_) = runtime.migrate(p, pool)
  let assert Ok(db) = runtime.open(p, pool)
  let assert Ok(#(_, folio.Accepted(1))) =
    runtime.submit(db, "first", record, "x")
  let assert Ok(_) = runtime.submit(db, "waiting", schedule, "x")
  io.println("Seeded a version-one receipt and undelivered deadline")
}

fn restore(pool: process.Name(pog.Message)) {
  let version =
    codec.upgrade("booking", codec.text, codec.pair(codec.text, codec.integer))
  let #(p, record, _, values) =
    app(version, fn(c) {
      case c {
        codec.Previous(id) -> id
        codec.Current(pair) -> pair.0
      }
    })
  let assert Ok(db) = runtime.open(p, pool)
  let assert Ok(#(_, folio.Accepted(1))) =
    runtime.submit(db, "first", record, codec.Previous("x"))
  // Seeded ten milliseconds after the seed turn: due by the restore.
  let assert [w] = timing.ready(db, 1, 10)
  let assert Ok(_) = runtime.deliver(db, w)
  let assert Ok(#(_, folio.Accepted(3))) =
    runtime.submit(db, "new", record, codec.Current(#("x", 2)))
  let assert Ok(folio.Reproduced) = folio.replay_delivery(db, w)
  let assert Ok(folio.Reproduced) = folio.replay(db, "first")
  process.sleep(10)
  let assert Ok(1) = runtime.prune_traces(db, 1, 1)
  let assert Ok(3) = runtime.prune_traces(db, 1, 10)
  let assert Ok(0) = runtime.prune_traces(db, 1, 10)
  let assert Error(error.TraceExpired) = folio.replay(db, "first")
  let assert Ok(#(_, folio.Accepted(1))) =
    runtime.submit(db, "first", record, codec.Previous("x"))
  let assert Ok(_) = runtime.deliver(db, w)
  let assert Ok(option.Some(3)) = runtime.inspect(db, data.reader(values)("x"))
  let assert Ok([]) = runtime.ready(db, 10)
  io.println(
    "Restored pending v1 deadline under v2, replayed it and retained deduplication after pruning",
  )
}

pub fn main() {
  case role() {
    "seed" -> seed(check.connect())
    "restore" -> restore(check.database("restored"))
    _ -> panic as "run via scripts/check"
  }
}
