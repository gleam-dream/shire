//// A limit for one call, spent at every stage that can hold it. Each case
//// submits with 1,000 ms, reads the answer, and sends the same ID again once
//// the obstacle is gone: every credit is there once.
//// Run on a disposable cluster: `scripts/bench patience`.

import adversity_support.{sql} as s
import bank
import check
import folio/error
import folio/port
import folio/runtime
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import installed
import pog

@external(erlang, "check_ffi", "micros")
fn micros() -> Int

const limit = 1000

type Bench {
  Bench(
    store: runtime.Store(port.Postgres),
    app: bank.Bank(port.Postgres),
    mine: pog.Connection,
    look: pog.Connection,
    other: pog.Connection,
  )
}

fn credit(on: Bench, ms: Int, id: String, to: String) {
  runtime.submit(runtime.within(on.store, ms), id, on.app.credit, #(to, 1))
}

/// Submit once under the limit, check the answer, and that the call kept to
/// its limit.
fn meets(
  on: Bench,
  stage: String,
  id: String,
  to: String,
  expected: Result(Nil, error.Fault),
) -> Nil {
  let from = micros()
  let answer = case credit(on, limit, id, to) {
    Ok(_) -> Ok(Nil)
    Error(fault) -> Error(fault)
  }
  let ms = { micros() - from } / 1000
  io.println(
    string.pad_end(stage, 34, " ")
    <> string.pad_start(int.to_string(ms), 5, " ")
    <> " ms  "
    <> string.inspect(answer),
  )
  let assert True = answer == expected as string.inspect(#(stage, answer))
  let assert True = ms <= limit + 60 as stage
  Nil
}

fn receipts(on: Bench, id: String) -> Int {
  s.scalar(
    on.look,
    "SELECT count(*) FROM bank.folio_journal WHERE id = 'input:" <> id <> "'",
  )
}

fn balance(on: Bench, of: String) -> Int {
  s.scalar(
    on.look,
    "SELECT coalesce(max(balance), 0) FROM bank.accounts WHERE id = '"
      <> of
      <> "'",
  )
}

/// Send the ID again with time enough: the credit is there exactly once.
fn settles(on: Bench, id: String, to: String, before: Int) -> Nil {
  let assert Ok(_) = credit(on, 10_000, id, to) as id
  let assert Ok(_) = credit(on, 10_000, id, to) as id
  let assert True = balance(on, to) == before + 1 as id
  let assert 1 = receipts(on, id) as id
  Nil
}

/// Hold a row, a connection or anything else for `ms`, in another process.
fn holding(db: pog.Connection, statement: String, ms: Int) -> Nil {
  let held = process.new_subject()
  process.spawn(fn() {
    pog.transaction(db, fn(tx) {
      sql(tx, statement)
      process.send(held, Nil)
      process.sleep(ms)
      Ok(Nil)
    })
  })
  let assert Ok(Nil) = process.receive(held, 5000)
  Nil
}

fn slow_write(db: pog.Connection, body: String) -> Nil {
  sql(
    db,
    "CREATE OR REPLACE FUNCTION bank.slow() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN "
      <> body
      <> " RETURN NEW; END $$",
  )
}

fn obstructed(on: Bench, timing: String, body: String) -> Nil {
  slow_write(on.look, body)
  sql(
    on.look,
    "CREATE " <> timing <> " FOR EACH ROW EXECUTE FUNCTION bank.slow()",
  )
}

fn clear(on: Bench) -> Nil {
  sql(on.look, "DROP TRIGGER slow ON bank.accounts")
}

const write = "TRIGGER slow BEFORE INSERT OR UPDATE ON bank.accounts"

const at_commit =
  "CONSTRAINT TRIGGER slow AFTER INSERT OR UPDATE ON bank.accounts DEFERRABLE INITIALLY DEFERRED"

fn background(work: fn() -> a) -> process.Subject(a) {
  let done = process.new_subject()
  process.spawn(fn() { process.send(done, work()) })
  done
}

/// Every one of the pool's connections serves again, and none is left in a
/// transaction.
fn healthy(on: Bench) -> Nil {
  process.sleep(300)
  let all =
    list.map(list.repeat(Nil, 16), fn(_) {
      background(fn() { sql(on.mine, "SELECT 1 FROM pg_sleep(0.05)") })
    })
  list.each(all, fn(one) {
    let assert Ok(Nil) = process.receive(one, 5000)
  })
  let assert 0 =
    s.scalar(
      on.look,
      "SELECT count(*) FROM pg_stat_activity WHERE state LIKE 'idle in%'",
    )
  Nil
}

pub fn main() -> Nil {
  let pool = check.connect()
  let assert Ok(app) = bank.new(bank.postgres())
  let on =
    Bench(
      store: installed.open(app.program, pool),
      app:,
      mine: pog.named_connection(pool),
      look: pog.named_connection(check.connect()),
      other: pog.named_connection(check.connect()),
    )
  let assert Ok(_) = credit(on, 10_000, "open", "a")
  meets(on, "nothing in the way", "quiet", "b", Ok(Nil))

  // The instance's queue: an earlier turn of the account takes 3 s.
  obstructed(on, write, "PERFORM pg_sleep(3);")
  let first = background(fn() { credit(on, 10_000, "holder", "c") })
  process.sleep(100)
  meets(on, "the instance's queue", "instance", "c", Error(error.Busy))
  let assert Ok(Ok(_)) = process.receive(first, 10_000)

  // The context's places: eight turns at a time, on other accounts.
  let crowd =
    list.index_map(list.repeat(Nil, 16), fn(_, i) {
      let id = "crowd" <> int.to_string(i)
      background(fn() { credit(on, 60_000, id, id) })
    })
  process.sleep(100)
  meets(on, "the context's places", "place", "d", Error(error.Busy))
  list.each(crowd, fn(one) {
    let assert Ok(Ok(_)) = process.receive(one, 60_000)
  })

  // One statement that takes too long.
  meets(on, "a statement", "statement", "e", Error(error.Busy))
  clear(on)
  healthy(on)
  settles(on, "instance", "c", 1)
  settles(on, "place", "d", 0)
  settles(on, "statement", "e", 0)

  // The pool.
  let busy =
    list.map(list.repeat(Nil, 16), fn(_) {
      background(fn() { sql(on.mine, "SELECT 1 FROM pg_sleep(4)") })
    })
  process.sleep(100)
  meets(on, "a connection", "connection", "f", Error(error.Busy))
  list.each(busy, fn(one) {
    let assert Ok(Nil) = process.receive(one, 20_000)
  })
  healthy(on)
  settles(on, "connection", "f", 0)

  // A lock, tried again and again.
  holding(on.other, "SELECT FROM bank.accounts WHERE id = 'a' FOR UPDATE", 2000)
  meets(on, "a lock", "lock", "a", Error(error.Busy))
  // A receipt answers beside it.
  meets(on, "a lock, with a receipt", "open", "a", Ok(Nil))
  process.sleep(1200)
  settles(on, "lock", "a", 1)

  // Conflicts and their pauses.
  obstructed(on, write, "RAISE serialization_failure;")
  meets(on, "conflicts and pauses", "retry", "g", Error(error.Busy))
  clear(on)
  settles(on, "retry", "g", 0)

  // A COMMIT that takes 3 s: it goes through after the caller has gone.
  obstructed(on, at_commit, "PERFORM pg_sleep(3);")
  meets(on, "COMMIT", "commit", "h", Error(error.Uncertain))
  let assert 0 = receipts(on, "commit")
  process.sleep(3000)
  let assert 1 = receipts(on, "commit")
  deadlines(on)
  clear(on)
  healthy(on)
  settles(on, "commit", "h", 0)

  // The same, sent again while the first COMMIT is still at work.
  obstructed(on, at_commit, "PERFORM pg_sleep(3);")
  meets(on, "COMMIT, again", "again", "i", Error(error.Uncertain))
  meets(on, "its ID, while it still commits", "again", "i", Error(error.Busy))
  process.sleep(2000)
  clear(on)
  settles(on, "again", "i", 0)

  // Callers that are killed while they wait leave nothing behind.
  abandoned(on)

  // A port that computes without a query is not interrupted, and does not
  // commit.
  computes(on, pool)

  // Every connection's server process stops answering.
  silent(on)
  io.println(
    "patience: every stage kept to its limit, and each ID settled once",
  )
}

@external(erlang, "folio_ffi", "clock")
fn clock() -> Int

@external(erlang, "folio_ffi", "with_connection")
fn with_connection(
  pool: pog.Connection,
  until: Int,
  work: fn(pog.Connection) -> a,
) -> Result(a, Nil)

/// What ends a COMMIT that takes 3 s: the driver's deadline, and nothing else.
/// The control has a late one, and the server's own limit does not end it.
fn deadlines(on: Bench) -> Nil {
  let commit = fn(id, deadline) {
    let from = clock()
    let answer = {
      use conn <- with_connection(on.mine, from + deadline)
      use tx <- pog.transaction(conn)
      sql(tx, "SET LOCAL statement_timeout = 900")
      sql(tx, "INSERT INTO bank.accounts VALUES ('" <> id <> "', 1)")
      Ok(Nil)
    }
    #(answer, clock() - from)
  }
  let assert #(Ok(Error(_)), ms) = commit("deadline", limit)
  let assert True = ms <= limit + 60 as int.to_string(ms)
  let assert #(Ok(Ok(Nil)), late) = commit("late deadline", limit + 4000)
  let assert True = late > 2900 as int.to_string(late)
  io.println(
    "a driver's deadline ended COMMIT after "
    <> int.to_string(ms)
    <> " ms; CONTROL, a late one let it take "
    <> int.to_string(late)
    <> " ms, past a statement_timeout of 900 ms",
  )
}

/// Thirty callers killed in a queue. The next one is served at once when the
/// obstacle has gone.
fn abandoned(on: Bench) -> Nil {
  obstructed(
    on,
    write,
    "IF NEW.id = 'l' AND NEW.balance = 1 THEN PERFORM pg_sleep(1); END IF;",
  )
  let queued = fn(
    stage,
    hold: fn() -> process.Subject(a),
    key: fn(Int) -> String,
  ) {
    let held = hold()
    process.sleep(100)
    let callers =
      list.index_map(list.repeat(Nil, 30), fn(_, i) {
        process.spawn_unlinked(fn() {
          credit(on, 20_000, stage <> int.to_string(i), key(i))
        })
      })
    process.sleep(200)
    list.each(callers, process.kill)
    let assert Ok(_) = process.receive(held, 20_000)
    let from = micros()
    let assert Ok(_) = credit(on, limit, stage <> "after", key(0))
    let ms = { micros() - from } / 1000
    io.println(
      "after 30 callers killed, " <> stage <> ": " <> int.to_string(ms) <> " ms",
    )
    let assert True = ms < 200 as stage
    let assert True =
      list.all(list.index_map(callers, fn(_, i) { i }), fn(i) {
        receipts(on, stage <> int.to_string(i)) == 0
      })
      as stage
    healthy(on)
  }
  queued(
    "instance",
    fn() { background(fn() { credit(on, 10_000, "long1", "l") }) },
    fn(_) { "l" },
  )
  queued(
    "pool",
    fn() {
      let busy =
        list.map(list.repeat(Nil, 16), fn(_) {
          background(fn() { sql(on.mine, "SELECT 1 FROM pg_sleep(1)") })
        })
      background(fn() {
        process.sleep(1000)
        list.length(busy)
      })
    },
    fn(i) { "m" <> int.to_string(i) },
  )
  clear(on)
}

fn computes(on: Bench, pool) -> Nil {
  let slow = bank.postgres()
  let assert Ok(app) =
    bank.new(
      bank.Ports(
        ..slow,
        credit: port.postgres(
          load: fn(_, _) {
            process.sleep(1500)
            Ok(#(0, Nil))
          },
          save: fn(_, _) { Ok(Nil) },
        ),
      ),
    )
  let store = installed.open(app.program, pool) |> runtime.within(limit)
  let from = micros()
  let answer = runtime.submit(store, "compute", app.credit, #("j", 1))
  let assert Error(error.Busy) = answer
  io.println(
    "a port that computes for 1.5 s     "
    <> int.to_string({ micros() - from } / 1000)
    <> " ms  Busy",
  )
  let assert 0 = receipts(on, "compute")
  let from = micros()
  let assert Error(error.Busy) =
    runtime.read(store, fn(db) {
      process.sleep(1500)
      port.rows(db, pog.execute(pog.query("SELECT 1"), _))
    })
  io.println(
    "a read that computes for 1.5 s     "
    <> int.to_string({ micros() - from } / 1000)
    <> " ms  Busy",
  )
  healthy(on)
}

@external(erlang, "patience_ffi", "signal")
fn signal(pids: List(Int), signal: String) -> Nil

fn silent(on: Bench) -> Nil {
  let assert Ok(pog.Returned(rows: pids, ..)) =
    pog.query(
      "SELECT pid FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()",
    )
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(on.look)
  signal(pids, "STOP")
  meets(on, "a server that is silent", "silent", "k", Error(error.Busy))
  signal(pids, "CONT")
  healthy(on)
  settles(on, "silent", "k", 0)
  Nil
}
