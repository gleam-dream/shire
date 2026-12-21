//// Long effect chains and a large group read, with memory measured.
////
//// A chain of 1000 self-addressed hops runs through the poller: each hop
//// must apply once, child IDs stay constant-size, at most one hop is
//// pending at a time, and neither the worker nor the VM retains memory per
//// hop. A 50,000-row group read is measured for time, trace size and
//// memory, and a bounded read refuses it before decoding any row.

import adversity_support as s
import check
import folio/codec
import folio/context
import folio/data
import folio/error
import folio/runtime
import folio/storage
import folio/workflow
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import pog

@external(erlang, "adversity_ffi", "settled_memory")
fn settled_memory() -> Int

@external(erlang, "adversity_ffi", "process_memory")
fn process_memory(pid: process.Pid) -> Int

@external(erlang, "adversity_ffi", "supervisor_worker")
fn supervisor_worker(sup: process.Pid) -> process.Pid

const hops = 1000

const rows = 50_000

type App(mode) {
  App(
    program: context.Definition(mode),
    hop: workflow.Address(#(String, Int), Int, Nil),
    total: workflow.Address(String, Int, Nil),
    bounded: workflow.Address(String, Int, Nil),
    steps: storage.Table(storage.Whole(storage.Keyed), String, Int),
    items: storage.Groups(String, String, Int),
  )
}

fn app(name: String) -> App(mode) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, steps) = storage.table(ctx, "steps", codec.text, codec.integer)
  let #(ctx, items) =
    storage.groups(ctx, "items", codec.text, codec.text, codec.integer)
  let #(ctx, hop) =
    workflow.at(
      ctx,
      "hop",
      key: fn(c: #(String, Int)) { c.0 },
      command: codec.pair(codec.text, codec.integer),
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, total) =
    workflow.at(
      ctx,
      "total",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, bounded) =
    workflow.at(
      ctx,
      "bounded",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let chain =
    workflow.define(
      hop,
      storage.value(steps, fn(c: #(String, Int)) { c.0 }, 0),
      decide: fn(n, _, c: #(String, Int), _) { workflow.Accept(n + 1, c) },
      evolve: fn(n, _) { n + 1 },
      react: fn(_, c, _) {
        case c.1 < hops {
          True -> [workflow.send(hop, #(c.0, c.1 + 1))]
          False -> []
        }
      },
    )
  let summing = fn(ep, read) {
    workflow.define(
      ep,
      storage.rows(
        load: fn(k) {
          use all <- data.read(read(data.within(items, k)))
          data.yield(#(Nil, all))
        },
        project: fn(loaded) { loaded },
        save: fn(_, _, _) { [] },
      ),
      decide: fn(_, all: List(#(String, Int)), _, _) {
        let sum = list.fold(all, 0, fn(acc, row) { acc + row.1 })
        workflow.Accept(sum, Nil)
      },
      evolve: fn(_, _) { Nil },
      react: fn(_, _, _) { [] },
    )
  }
  let assert Ok(program) =
    ctx
    |> context.workflow(chain)
    |> context.workflow(summing(total, data.all))
    |> context.workflow(summing(bounded, fn(t) { data.at_most(t, 1000) }))
    |> context.build
  App(program, hop, total, bounded, steps, items)
}

fn mb(bytes: Int) -> String {
  int.to_string(bytes / 1024) <> " KiB"
}

fn chain(admin: pog.Connection, app: App(mode), db) -> String {
  let before = settled_memory()
  let began = s.millis()
  let assert Ok(run) = runtime.start(db, 1)
  let worker = supervisor_worker(run.pid)
  let assert Ok(_) = runtime.submit(db, "chain", app.hop, #("c", 1))
  // Sample while the chain runs: at most one hop pending, bounded worker.
  let samples =
    list.map(s.repeat(10, fn(i) { i }), fn(_) {
      process.sleep(150)
      #(
        s.scalar(admin, "SELECT count(*) FROM adv_memory.folio_pending"),
        process_memory(worker),
      )
    })
  s.until(
    fn() { runtime.inspect(db, data.reader(app.steps)("c")) == Ok(Some(hops)) },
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
      "SELECT count(DISTINCT length(id)) FROM adv_memory.folio_journal WHERE machine='hop' AND id LIKE 'work:%'",
    )
      == 1,
    "child IDs are constant-size",
  )
  s.check(
    s.scalar(
      admin,
      "SELECT count(*) FROM adv_memory.folio_journal WHERE machine='hop'",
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

fn big_read(admin: pog.Connection, app: App(mode), db) -> String {
  s.sql(
    admin,
    "INSERT INTO adv_memory.items SELECT 'big', 'i'||lpad(g::text,6,'0'), '1' FROM generate_series(1,"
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
      "SELECT length(trace::text) FROM adv_memory.folio_journal WHERE id='input:sum'",
    )
  s.check(after - before < 64 * 1024 * 1024, "no retained memory after read")
  // A bounded read refuses before decoding, leaving no receipt.
  let began = s.millis()
  let assert Error(error.ReadLimit("items", 1000)) =
    runtime.submit(db, "bounded", app.bounded, "big")
  let refused = s.millis() - began
  let assert Ok(runtime.NotRecorded) = runtime.replay(db, "bounded")
  // Replay of the big read uses only the recorded trace.
  let began = s.millis()
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "sum")
  let replayed = s.millis() - began
  int.to_string(rows)
  <> "-row group read in "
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
  let app = app("adv_memory")
  let assert Ok(_) = runtime.migrate(app.program, pool)
  let assert Ok(db) = runtime.open(app.program, pool)
  let chained = chain(admin, app, db)
  let read = big_read(admin, app, db)
  io.println("Memory: " <> chained <> "; " <> read)
}
