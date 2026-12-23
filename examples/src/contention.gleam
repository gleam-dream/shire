//// What a flood does to a caller that has nothing to do with it, with the
//// flood's store on the callers' pool and on a pool of its own.
////
//// Load arrives at a fixed rate, each call in a process of its own, so a slow
//// system is not offered less. The other caller sends 100 commands a second
//// to accounts that nobody else uses, and a neighbour 50 to another context
//// on its own pool: if that one is slow too, the machine is full, and the
//// numbers say nothing about the context.
////
////     ROUNDS=5 ONLY=backlog scripts/bench contention

import bank
import check
import folio/error
import folio/port.{type Postgres}
import folio/runtime
import folio/telemetry
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import gleam/time/duration
import installed
import pog
import reminders

type Source

@external(erlang, "contention_ffi", "reset")
fn reset() -> Nil

@external(erlang, "contention_ffi", "event")
fn event(class: String, event: telemetry.Event) -> Nil

@external(erlang, "contention_ffi", "offer")
fn offer(class: String, rate: Int, ms: Int, work: fn(Int) -> String) -> Source

@external(erlang, "contention_ffi", "wait")
fn wait(source: Source) -> Nil

@external(erlang, "contention_ffi", "line")
fn line(class: String, ms: Int) -> String

@external(erlang, "contention_ffi", "env")
fn env(name: String, default: String) -> String

@external(erlang, "contention_ffi", "md5")
fn md5(text: String) -> String

@external(erlang, "contention_ffi", "pad")
fn pad(n: Int) -> String

@external(erlang, "check_ffi", "micros")
fn micros() -> Int

type Db =
  process.Name(pog.Message)

type Load {
  Quiet
  /// Credits a second over 64 accounts.
  Commands(rate: Int, ids: Ids)
  /// This many reminders, all due at once.
  Backlog(items: Int)
  /// This many due credits to one account, and callers of the same account.
  OneAccount(rate: Int, items: Int)
}

type Ids {
  InOrder
  Random
}

type Pools {
  OnePool
  TwoPools
}

type World {
  World(
    callers: Db,
    flood: Db,
    neighbour: Db,
    look: Db,
    bank: bank.Bank(Postgres),
    reviews: reminders.Reminders(Postgres),
  )
}

const ms = 3000

pub fn main() -> Nil {
  let assert Ok(bank) = bank.new(bank.postgres())
  let assert Ok(reviews) = reminders.new(reminders.postgres())
  let connect = check.connect
  let w =
    World(
      callers: connect(),
      flood: connect(),
      neighbour: connect(),
      look: connect(),
      bank:,
      reviews:,
    )
  let assert Ok(rounds) = int.parse(env("ROUNDS", "3"))
  [
    #("quiet", Quiet, 100_000),
    #("commands, IDs in order", Commands(2500, InOrder), 100_000),
    #("commands, random IDs", Commands(2500, Random), 100_000),
    #("backlog", Backlog(6000), 100_000),
    #("backlog, new installation", Backlog(6000), 0),
    #("callers and backlog of one account", OneAccount(300, 4000), 100_000),
  ]
  |> list.filter(fn(of) { string.contains(of.0, env("ONLY", "")) })
  |> list.each(fn(of) {
    let #(name, load, rows) = of
    use round <- list.each(
      list.index_map(list.repeat(Nil, rounds), fn(_, i) { i }),
    )
    let pools = case load, round % 2 {
      Quiet, _ -> [OnePool]
      _, 0 -> [OnePool, TwoPools]
      _, _ -> [TwoPools, OnePool]
    }
    use pools <- list.each(pools)
    fill(w, rows)
    io.println("\n" <> name <> ", " <> string.inspect(pools))
    run(w, load, pools)
  })
}

fn sql(db: Db, statement: String) -> Nil {
  let assert Ok(_) =
    pog.query(statement)
    |> pog.timeout(120_000)
    |> pog.execute(pog.named_connection(db))
    as statement
  Nil
}

/// Both contexts as a new installation, or with this many earlier receipts of
/// each kind, instances and rows, spread over the range of their keys.
fn fill(w: World, rows: Int) -> Nil {
  installed.emptied(w.look, "bank")
  installed.emptied(w.look, "reminders")
  let sample = md5("sample")
  let assert Ok(_) =
    installed.open(w.bank.program, w.look)
    |> runtime.submit("sample", w.bank.credit, #(sample, 1))
  let assert Ok(_) =
    installed.open(w.reviews.program, w.look)
    |> runtime.submit("sample", w.reviews.start, sample)
  let series = "generate_series(1, " <> int.to_string(rows) <> ") AS n"
  list.each(
    [#("bank", "credit", "move"), #("reminders", "start", "reminder")],
    fn(of) {
      let #(schema, workflow, other) = of
      sql(w.look, "INSERT INTO " <> schema <> ".folio_journal
          (id, owner, machine, command, moment, result, detail, trace)
        SELECT kind || md5(n::text), owner, machine, command, moment, result,
          detail, trace
        FROM " <> schema <> ".folio_journal, " <> series <> ",
          unnest(ARRAY['input:', 'work:']) AS kind")
      // An owner begins with the workflow's name, so each has its own pages.
      sql(
        w.look,
        "INSERT INTO " <> schema <> ".folio_instances (owner, revision, turn)
        SELECT replace(replace(owner, '" <> sample <> "', md5(n::text)), '" <> workflow <> "', name), 1, turn
        FROM " <> schema <> ".folio_instances, " <> series <> ",
          unnest(ARRAY['" <> workflow <> "', '" <> other <> "']) AS name",
      )
    },
  )
  sql(w.look, "INSERT INTO bank.accounts (id, balance)
    SELECT md5(n::text), 1 FROM " <> series)
  sql(w.look, "INSERT INTO reminders.reviews (item)
    SELECT md5(n::text) FROM " <> series)
  sql(w.look, "INSERT INTO reminders.counts (item, count)
    SELECT md5(n::text), 1 FROM " <> series)
  sql(w.look, "VACUUM ANALYZE")
}

fn account(n: Int) -> String {
  md5(int.to_string(n))
}

fn run(w: World, load: Load, pools: Pools) -> Nil {
  reset()
  let run = int.to_string(micros())
  let flood = case pools {
    OnePool -> w.callers
    TwoPools -> w.flood
  }
  let credit = fn(on, class, ids, account: fn(Int) -> String) {
    let store =
      installed.open(w.bank.program, on) |> installed.observed(event(class, _))
    fn(i) {
      let id = case ids {
        InOrder -> class <> run <> pad(i)
        Random -> md5(class <> run <> pad(i))
      }
      runtime.submit(store, id, w.bank.credit, #(account(i), 1)) |> ended
    }
  }
  let remind = fn(on, class) {
    let store =
      installed.open(w.reviews.program, on)
      |> installed.observed(event(class, _))
    fn(i) {
      let id = md5(class <> run <> pad(i))
      runtime.submit(store, id, w.reviews.start, id) |> ended
    }
  }
  let unused = fn(i) { account(1000 + i) }
  let #(other, neighbour) = case load {
    Backlog(_) -> #(
      remind(w.callers, "other caller"),
      credit(w.neighbour, "neighbour", Random, unused),
    )
    Quiet | Commands(_, Random) | OneAccount(..) -> #(
      credit(w.callers, "other caller", Random, unused),
      remind(w.neighbour, "neighbour"),
    )
    Commands(_, InOrder) -> #(
      credit(w.callers, "other caller", InOrder, unused),
      remind(w.neighbour, "neighbour"),
    )
  }
  let work = fn(program, workflow, rows) {
    fn() {
      sql(w.look, rows)
      let assert Ok(worker) =
        installed.open(program, flood)
        |> installed.observed(event(workflow, _))
        |> runtime.start(duration.milliseconds(20))
      fn() {
        let assert Ok(Nil) = runtime.stop(worker.data)
        Nil
      }
    }
  }
  let #(start, extra, classes) = case load {
    Quiet -> #(fn() { fn() { Nil } }, [], [])
    Commands(rate, ids) -> #(
      fn() { fn() { Nil } },
      [
        fn() {
          credit(flood, "flood", ids, fn(i) { account(1 + i % 64) })
          |> offer("flood", rate, ms, _)
        },
      ],
      ["flood"],
    )
    Backlog(items) -> #(
      work(w.reviews.program, "worker", reminders_due(run, items)),
      [],
      ["worker"],
    )
    OneAccount(rate, items) -> #(
      work(w.bank.program, "worker", credits_due(run, items)),
      [
        fn() {
          credit(w.callers, "same account", Random, fn(_) { account(1) })
          |> offer("same account", rate, ms, _)
        },
      ],
      ["same account", "worker"],
    )
  }
  let stop = start()
  let sources = [
    offer("other caller", 100, ms, other),
    offer("neighbour", 50, ms, neighbour),
    ..list.map(extra, fn(source) { source() })
  ]
  list.each(sources, wait)
  stop()
  process.sleep(100)
  list.each(["other caller", "neighbour", ..classes], fn(class) {
    io.println(line(class, ms))
  })
}

fn ended(result: Result(a, error.Fault)) -> String {
  case result {
    Ok(_) -> "ok"
    Error(error.Busy) -> "busy"
    Error(fault) -> string.inspect(fault)
  }
}

/// Copies of the sample's pending reminder, each of an item of its own.
fn reminders_due(run: String, items: Int) -> String {
  let item = "md5('" <> run <> "' || n)"
  "WITH made AS (INSERT INTO reminders.reviews (item) SELECT "
  <> item
  <> " FROM generate_series(1, "
  <> int.to_string(items)
  <> ") AS n) "
  <> due(
    "reminders",
    "reminder",
    run,
    items,
    "replace(command, '" <> md5("sample") <> "', " <> item <> ")",
  )
}

/// Copies of the sample's credit, all to one account. A pair holds its first
/// part as Base64 for URLs.
fn credits_due(run: String, items: Int) -> String {
  let part = fn(text) {
    "rtrim(translate(encode(convert_to('"
    <> text
    <> "', 'UTF8'), 'base64'), '+/', '-_'), '=')"
  }
  due(
    "bank",
    "credit",
    run,
    items,
    "replace(command, "
      <> part(md5("sample"))
      <> ", "
      <> part(account(1))
      <> ")",
  )
}

fn due(
  schema: String,
  workflow: String,
  run: String,
  items: Int,
  command: String,
) -> String {
  "INSERT INTO "
  <> schema
  <> ".folio_pending (id, due, machine, command, slot, depth)
  SELECT 'work:' || md5('"
  <> run
  <> "' || n),
    floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint + 700, '"
  <> workflow
  <> "', "
  <> command
  <> ", NULL, 0
  FROM (SELECT command FROM "
  <> schema
  <> ".folio_journal
      WHERE id = 'input:sample') s,
    generate_series(1, "
  <> int.to_string(items)
  <> ") AS n"
}
