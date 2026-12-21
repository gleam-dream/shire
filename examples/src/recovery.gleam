//// Run in separate VMs against a source database and its restored copy.

import check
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
import gleam/string
import pog
import timing

@external(erlang, "check_ffi", "role")
fn role() -> String

fn app(command: codec.Codec(c), key: fn(c) -> String) {
  let ctx = context.rooted("recovery", codec.text)
  let #(ctx, values) =
    storage.table(ctx, "aggregate", codec.text, codec.integer)
  let #(ctx, record) =
    workflow.at(
      ctx,
      "record",
      key: key,
      command: command,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, schedule) =
    workflow.at(
      ctx,
      "schedule",
      key: key,
      command: command,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let m =
    workflow.define(
      record,
      storage.value(values, key, 0),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
      evolve: fn(n, d) { n + d },
      react: fn(_, _, _) { [] },
    )
  let producer =
    workflow.define(
      schedule,
      storage.rows(
        load: fn(_) { data.yield(#(Nil, Nil)) },
        project: fn(pair) { pair },
        save: fn(_, _, _) { [] },
      ),
      decide: fn(_, _, c, _) { workflow.Accept(Nil, c) },
      evolve: fn(_, _) { Nil },
      react: fn(_, c, t) {
        [workflow.arm(record, c, slot: "later", due: t + 10)]
      },
    )
  let assert Ok(p) =
    ctx |> context.workflow(m) |> context.workflow(producer) |> context.build
  #(p, record, schedule, values)
}

fn seed(pool: process.Name(pog.Message)) {
  let #(p, record, schedule, _) =
    app(codec.initial("booking", codec.text), fn(x) { x })
  let assert Ok(_) = runtime.migrate(p, pool)
  let assert Ok(db) = runtime.open(p, pool)
  let assert Ok(#(_, runtime.Accepted(1))) =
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
  // The restored copy holds exactly the seeded deadline, at the due time
  // and with the ID its turn armed: ten milliseconds after that turn.
  let assert Ok(option.Some(waiting)) = runtime.audit(db, "waiting")
  let assert Ok(runtime.Backlog(pending: 1, ..)) = runtime.backlog(db)
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(db, "first", record, codec.Previous("x"))
  // Seeded ten milliseconds after the seed turn: due by the restore.
  let assert [w] = timing.ready(db, 1, 10)
  let assert True = runtime.due(w) == waiting.time + 10
  let assert True = string.contains(waiting.trace, runtime.id(w))
  let assert Ok(_) = runtime.deliver(db, w)
  let assert Ok(#(_, runtime.Accepted(3))) =
    runtime.submit(db, "new", record, codec.Current(#("x", 2)))
  let assert Ok(runtime.Reproduced) = runtime.replay_delivery(db, w)
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "first")
  process.sleep(10)
  let assert Ok(1) = runtime.prune_traces(db, 1, 1)
  let assert Ok(3) = runtime.prune_traces(db, 1, 10)
  let assert Ok(0) = runtime.prune_traces(db, 1, 10)
  let assert Error(error.TraceExpired) = runtime.replay(db, "first")
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(db, "first", record, codec.Previous("x"))
  let assert Ok(_) = runtime.deliver(db, w)
  let assert Ok(option.Some(3)) = runtime.inspect(db, data.reader(values)("x"))
  let assert Ok([]) = runtime.ready(db, 10)
  let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(db)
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
