//// Long effect chains and a large read, with memory measured.
////
//// A chain of 1000 self-addressed hops runs through the poller: each hop
//// waits a millisecond, because a chain without a wait ends after 100. Each
//// must apply once, child IDs stay constant-size, at most one hop is
//// pending at a time, and neither the worker nor the VM retains memory per
//// hop. A 50,000-row read is measured for time, trace size and memory, and
//// a port that counts first refuses the batch before decoding any row.
////
//// The store is not `checked`: these are measurements, and it would double
//// the reads. The chain's end and the sum show what the ports saved and read.

import adversity_memory/sql
import adversity_support as s
import check
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import installed
import pog
import shire/codec
import shire/context
import shire/error
import shire/port.{type Db, type Port, type Postgres, type Reading}
import shire/runtime
import shire/workflow

@external(erlang, "adversity_ffi", "settled_memory")
fn settled_memory() -> Int

@external(erlang, "adversity_ffi", "process_memory")
fn process_memory(pid: process.Pid) -> Int

@external(erlang, "adversity_ffi", "supervisor_worker")
fn supervisor_worker(sup: process.Pid) -> process.Pid

const hops = 1000

const rows = 50_000

/// The most items the bounded workflow reads.
const most = 1000

type App {
  App(
    program: context.Definition(Postgres),
    hop: workflow.Address(#(String, Int), Int, Nil),
    total: workflow.Address(String, Int, Nil),
    bounded: workflow.Address(String, Int, Nil),
  )
}

/// The state is how many hops the chain has made.
fn hopping() -> Port(Postgres, #(String, Int), Int, Nil, Nil) {
  port.postgres(
    load: fn(db, c: #(String, Int)) {
      use row <- result.map(port.optional(db, sql.hops(_, c.0)))
      case row {
        Some(row) -> #(row.hops, Nil)
        None -> #(0, Nil)
      }
    },
    save: fn(db, s) {
      port.wrote(db, sql.put_hops(_, s.command.0, s.after), rows: 1)
    },
  )
}

type Items =
  List(#(String, Int))

/// The facts are the batch's items, once `admit` lets the batch be read.
fn batch(
  admit: fn(Db(Reading), String) -> Result(Nil, port.Failure),
) -> Port(Postgres, String, Nil, Items, Nil) {
  port.postgres(
    load: fn(db, id) {
      use _ <- result.try(admit(db, id))
      use items <- result.map(port.rows(db, sql.items(_, id)))
      #(Nil, list.map(items, fn(row) { #(row.item, row.amount) }))
    },
    save: fn(_, _) { Ok(Nil) },
  )
  |> port.recorded(
    state: codec.unit,
    facts: codec.list(codec.pair(codec.text, codec.integer)),
  )
}

fn at_most(
  db: Db(access),
  id: String,
  limit: Int,
) -> Result(Nil, port.Failure) {
  use counted <- result.try(port.one(db, sql.counted(_, id, limit + 1)))
  case counted.found <= limit {
    True -> Ok(Nil)
    False ->
      Error(port.unexpected("more than " <> int.to_string(limit) <> " items"))
  }
}

fn app() -> App {
  let ctx = context.rooted("adv_memory", codec.text) |> context.revision(1)
  let #(ctx, hop) =
    workflow.at(
      ctx,
      "hop",
      command: codec.pair(codec.text, codec.integer),
      key: fn(c) { c.0 },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, next) = workflow.deadline(ctx, "next", of: hop, to: hop)
  let #(ctx, total) =
    workflow.at(
      ctx,
      "total",
      command: codec.text,
      key: fn(k) { k },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, bounded) =
    workflow.at(
      ctx,
      "bounded",
      command: codec.text,
      key: fn(k) { k },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let chain =
    workflow.define(
      hop,
      hopping(),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, Nil) },
      evolve: fn(n, _) { n + 1 },
      react: fn(s, now) {
        let c: #(String, Int) = s.command
        let due = timestamp.add(now, duration.milliseconds(1))
        case c.1 < hops {
          True -> [workflow.arm(next, #(c.0, c.1 + 1), due:)]
          False -> []
        }
      },
    )
  let summing = fn(ep, port) {
    workflow.define(
      ep,
      port,
      decide: fn(_, all: Items, _, _) {
        let sum = list.fold(all, 0, fn(acc, row) { acc + row.1 })
        workflow.Accept(sum, Nil)
      },
      evolve: fn(_, _) { Nil },
      react: fn(_, _) { [] },
    )
  }
  let assert Ok(program) =
    ctx
    |> context.workflow(chain)
    |> context.workflow(summing(total, batch(fn(_, _) { Ok(Nil) })))
    |> context.workflow(summing(
      bounded,
      batch(fn(db, id) { at_most(db, id, most) }),
    ))
    |> context.build
  App(program, hop, total, bounded)
}

fn mb(bytes: Int) -> String {
  int.to_string(bytes / 1024) <> " KiB"
}

fn hopped(admin: pog.Connection, id: String) -> Int {
  case sql.hops(admin, id) {
    Ok(pog.Returned(rows: [row], ..)) -> row.hops
    _ -> 0
  }
}

fn chain(admin: pog.Connection, app: App, db) -> String {
  let before = settled_memory()
  let began = s.millis()
  let assert Ok(run) = runtime.start(db, duration.milliseconds(1))
  let worker = supervisor_worker(run.pid)
  let assert Ok(_) = runtime.submit(db, "chain", app.hop, #("c", 1))
  // Sample while the chain runs: at most one hop pending, bounded worker.
  let samples =
    list.map(s.repeat(10, fn(i) { i }), fn(_) {
      process.sleep(150)
      #(
        s.scalar(admin, "SELECT count(*) FROM adv_memory.shire_pending"),
        process_memory(worker),
      )
    })
  s.until(
    fn() { hopped(admin, "c") == hops },
    60_000,
    "the chain did not finish",
  )
  let elapsed = s.millis() - began
  let assert Ok(_) = runtime.stop(run.data)
  let after = settled_memory()
  s.check(list.all(samples, fn(p) { p.0 <= 1 }), "at most one hop pending")
  let peak = list.fold(samples, 0, fn(acc, p) { int.max(acc, p.1) })
  s.check(peak < 2 * 1024 * 1024, "worker memory stayed bounded")
  s.check(after - before < 32 * 1024 * 1024, "VM memory did not grow per hop")
  s.check(
    s.scalar(
      admin,
      "SELECT count(DISTINCT length(id)) FROM adv_memory.shire_journal WHERE machine='hop' AND id LIKE 'work:%'",
    )
      == 1,
    "child IDs are constant-size",
  )
  s.check(
    s.scalar(
      admin,
      "SELECT count(*) FROM adv_memory.shire_journal WHERE machine='hop'",
    )
      == hops,
    "each hop has one receipt",
  )
  int.to_string(hops)
  <> "-hop chain in "
  <> int.to_string(elapsed)
  <> " ms, worker peak "
  <> mb(peak)
  <> ", VM delta "
  <> mb(after - before)
}

fn big_read(admin: pog.Connection, app: App, db) -> String {
  s.sql(
    admin,
    "INSERT INTO adv_memory.items SELECT 'big', 'i'||lpad(g::text,6,'0'), 1 FROM generate_series(1,"
      <> int.to_string(rows)
      <> ") g",
  )
  let before = settled_memory()
  let began = s.millis()
  let assert Ok(#(_, runtime.Accepted(sum))) =
    runtime.submit(db, "sum", app.total, "big")
  let elapsed = s.millis() - began
  let after = settled_memory()
  s.check(sum == rows, "the read saw every row")
  let trace =
    s.scalar(
      admin,
      "SELECT length(trace::text) FROM adv_memory.shire_journal WHERE id='input:sum'",
    )
  s.check(after - before < 64 * 1024 * 1024, "no retained memory after read")
  // A bounded read refuses before decoding, leaving no receipt.
  let began = s.millis()
  let assert Error(error.Corrupt("port: more than 1000 items")) =
    runtime.submit(db, "bounded", app.bounded, "big")
  let refused = s.millis() - began
  let assert Ok(runtime.NotRecorded) = runtime.replay(db, "bounded")
  // Replay of the big read uses only the recorded trace.
  let began = s.millis()
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "sum")
  let replayed = s.millis() - began
  int.to_string(rows)
  <> "-row read in "
  <> int.to_string(elapsed)
  <> " ms with a "
  <> mb(trace)
  <> " trace and "
  <> mb(after - before)
  <> " retained, replayed in "
  <> int.to_string(replayed)
  <> " ms, bounded read refused in "
  <> int.to_string(refused)
  <> " ms"
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  let app = app()
  let db = installed.open(app.program, pool)
  let chained = chain(admin, app, db)
  let read = big_read(admin, app, db)
  io.println("Memory: " <> chained <> "; " <> read)
}
