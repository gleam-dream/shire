//// Run in separate VMs against a source database and its restored copy.

import check
import folio/codec
import folio/context
import folio/error
import folio/port.{type Port, type Postgres}
import folio/runtime
import folio/workflow
import gleam/erlang/process
import gleam/io
import gleam/option
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import installed
import pog
import recovery/sql
import releases
import timing

@external(erlang, "check_ffi", "role")
fn role() -> String

/// The state is how many times the booking was changed.
fn changes(key: fn(c) -> String) -> Port(Postgres, c, Int, Nil, Int) {
  port.postgres(
    load: fn(db, c) {
      use row <- result.map(port.optional(db, sql.changes(_, key(c))))
      case row {
        option.Some(row) -> #(row.changes, Nil)
        option.None -> #(0, Nil)
      }
    },
    save: fn(db, s) {
      port.wrote(db, sql.put_changes(_, key(s.command), s.after), rows: 1)
    },
  )
  |> port.recorded(state: codec.integer, facts: codec.unit)
}

fn app(revision: Int, command: codec.Codec(c), key: fn(c) -> String) {
  let ctx = context.rooted("recovery", codec.text) |> context.revision(revision)
  let #(ctx, record) =
    workflow.at(
      ctx,
      "record",
      command: command,
      key: key,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, schedule) =
    workflow.at(
      ctx,
      "schedule",
      command: command,
      key: key,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, later) = workflow.deadline(ctx, "later", of: schedule, to: record)
  let m =
    workflow.define(
      record,
      changes(key),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
      evolve: fn(n, d) { n + d },
      react: fn(_, _) { [] },
    )
  let producer =
    workflow.define(
      schedule,
      port.none()
        |> port.recorded(state: codec.unit, facts: codec.unit),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(s, t) {
        [
          workflow.arm(
            later,
            s.command,
            due: timestamp.add(t, duration.milliseconds(10)),
          ),
        ]
      },
    )
  let assert Ok(p) =
    ctx |> context.workflow(m) |> context.workflow(producer) |> context.build
  #(p, record, schedule)
}

fn first() {
  app(1, codec.initial("booking", codec.text), fn(x) { x })
}

fn seed(pool: process.Name(pog.Message)) {
  let #(p, record, schedule) = first()
  let db = runtime.checked(installed.open(p, pool))
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(db, "first", record, "x")
  let assert Ok(_) = runtime.submit(db, "waiting", schedule, "x")
  io.println("Seeded a version-one receipt and undelivered deadline")
}

/// The code that wrote the copy replays it. Then the next release changes the
/// command's format, and the newer code serves what the copy holds.
fn restore(pool: process.Name(pog.Message)) {
  let #(p, _, _) = first()
  let old = runtime.checked(installed.open(p, pool))
  let assert Ok(runtime.Reproduced) = runtime.replay(old, "first")
  releases.release(pog.named_connection(pool), "recovery", 1, 2, [])
  let version =
    codec.upgrade("booking", codec.text, codec.pair(codec.text, codec.integer))
  let #(p, record, _) =
    app(2, version, fn(c) {
      case c {
        codec.Previous(id) -> id
        codec.Current(pair) -> pair.0
      }
    })
  let db = runtime.checked(installed.open(p, pool))
  // The restored copy holds exactly the seeded deadline, at the due time
  // and with the ID its turn armed: ten milliseconds after that turn.
  let assert Ok(option.Some(waiting)) = runtime.audit(db, "waiting")
  let assert Ok(runtime.Backlog(pending: 1, ..)) = runtime.backlog(db)
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(db, "first", record, codec.Previous("x"))
  // Seeded ten milliseconds after the seed turn: due by the restore.
  let assert [w] = timing.ready(db, 1, 10)
  assert runtime.due(w)
    == timestamp.add(waiting.time, duration.milliseconds(10))
  let assert True = string.contains(waiting.trace, runtime.id(w))
  let assert Ok(_) = runtime.deliver(db, w)
  let assert Ok(#(_, runtime.Accepted(3))) =
    runtime.submit(db, "new", record, codec.Current(#("x", 2)))
  let assert Ok(runtime.Reproduced) = runtime.replay_delivery(db, runtime.id(w))
  // Evidence of another revision is not compared.
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(db, "first")
  process.sleep(10)
  let assert Ok(1) = runtime.prune_traces(db, duration.milliseconds(1), 1)
  let assert Ok(3) = runtime.prune_traces(db, duration.milliseconds(1), 10)
  let assert Ok(0) = runtime.prune_traces(db, duration.milliseconds(1), 10)
  let assert Error(error.TraceExpired) = runtime.replay(db, "first")
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(db, "first", record, codec.Previous("x"))
  let assert Ok(_) = runtime.deliver(db, w)
  let assert Ok(pog.Returned(rows: [sql.ChangesRow(changes: 3)], ..)) =
    sql.changes(pog.named_connection(pool), "x")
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
