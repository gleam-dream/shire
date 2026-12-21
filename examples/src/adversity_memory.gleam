//// Long effect chains and a large group read, with memory measured.
////
//// A chain of 1000 self-addressed hops runs through the poller: each hop
//// must apply once, child IDs stay constant-size, at most one hop is
//// pending at a time, and neither the worker nor the VM retains memory per
//// hop. A 50,000-row group read is measured for time, trace size and
//// memory, and a bounded read refuses it before decoding any row.

import adversity_support as s
import check
import folio
import folio/codec
import folio/data
import folio/error
import folio/runtime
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

type App {
  App(
    program: folio.Program,
    hop: folio.Endpoint(#(String, Int), Int, Nil),
    total: folio.Endpoint(String, Int, Nil),
    bounded: folio.Endpoint(String, Int, Nil),
    steps: data.Table(String, Int),
    items: data.Groups(String, String, Int),
  )
}

fn app(name: String) -> App {
  let ctx = folio.rooted(name, codec.text)
  let space = folio.space(ctx)
  let steps = data.table(space, "steps", codec.text, codec.integer)
  let items = data.groups(space, "items", codec.text, codec.text, codec.integer)
  let hop =
    folio.at(
      ctx,
      "hop",
      fn(c: #(String, Int)) { c.0 },
      codec.pair(codec.text, codec.integer),
      codec.integer,
      codec.unit,
    )
  let total =
    folio.at(ctx, "total", fn(k) { k }, codec.text, codec.integer, codec.unit)
  let bounded =
    folio.at(ctx, "bounded", fn(k) { k }, codec.text, codec.integer, codec.unit)
  let chain =
    folio.single(
      hop,
      fn(c) { data.get(steps, c.0) },
      0,
      folio.rule(
        fn(n, _, c: #(String, Int), _) { folio.Accept(n + 1, c) },
        fn(n, _) { n + 1 },
        fn(_, c, _) {
          case c.1 < hops {
            True -> [folio.send(hop, #(c.0, c.1 + 1))]
            False -> []
          }
        },
      ),
    )
  let summing = fn(ep, read) {
    folio.member(
      ep,
      fn(k) {
        use all <- data.read(read(data.within(items, k)))
        data.yield(#(Nil, all))
      },
      folio.rule(
        fn(_, all: List(#(String, Int)), _, _) {
          let sum = list.fold(all, 0, fn(acc, row) { acc + row.1 })
          folio.Accept(sum, Nil)
        },
        fn(_, _) { Nil },
        fn(_, _, _) { [] },
      ),
      fn(_, _, _) { [] },
    )
  }
  let assert Ok(program) =
    folio.build(ctx, [data.define(steps), data.grouped(items)], [
      chain,
      summing(total, data.all),
      summing(bounded, fn(t) { data.at_most(t, 1000) }),
    ])
  App(program, hop, total, bounded, steps, items)
}

fn mb(bytes: Int) -> String {
  int.to_string(bytes / 1024) <> " KiB"
}

fn chain(admin: pog.Connection, app: App, db) -> String {
  let before = settled_memory()
  let began = s.millis()
  let assert Ok(run) = runtime.start(db, 1)
  let worker = supervisor_worker(run.pid)
  let assert Ok(_) = runtime.submit(db, "chain", 0, app.hop, #("c", 1))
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
  let assert Ok(_) = runtime.stop(run)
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

fn big_read(admin: pog.Connection, app: App, db) -> String {
  s.sql(
    admin,
    "INSERT INTO adv_memory.items SELECT 'big', 'i'||lpad(g::text,6,'0'), '1' FROM generate_series(1,"
      <> int.to_string(rows)
      <> ") g",
  )
  let before = settled_memory()
  let began = s.millis()
  let assert Ok(#(_, folio.Accepted(sum))) =
    runtime.submit(db, "sum", 1, app.total, "big")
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
    runtime.submit(db, "bounded", 2, app.bounded, "big")
  let refused = s.millis() - began
  let assert Ok(folio.NotRecorded) = folio.replay(db, "bounded")
  // Replay of the big read uses only the recorded trace.
  let began = s.millis()
  let assert Ok(folio.Reproduced) = folio.replay(db, "sum")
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
