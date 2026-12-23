//// A limit for one call, spent at every stage that can hold it. Each case
//// submits with 1,000 ms, reads the answer, and sends the same ID again once
//// the obstacle is gone: every credit is there once.
////
//// An obstacle stays until the answer is there, and does not go by itself.
//// The limit is what is tested, so its time counts: see `beyond`.
//// Run on a disposable cluster: `scripts/bench patience`.

import adversity_support.{sql} as s
import bank
import check
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import pog
import shire/error
import shire/port
import shire/runtime

@external(erlang, "check_ffi", "micros")
fn micros() -> Int

const limit = 1000

/// How long a call may go on after its limit, in milliseconds.
const slack = 60

/// What the machine must give: a credit with nothing in its way within this
/// time. Otherwise a call can spend its limit before it meets the obstacle.
const quick = 250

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
  runtime.submit(
    runtime.within(on.store, duration.milliseconds(ms)),
    id,
    on.app.credit,
    #(to, 1),
  )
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
  let #(answer, ms, over) = {
    use <- timed(limit)
    case credit(on, limit, id, to) {
      Ok(_) -> Ok(Nil)
      Error(fault) -> Error(fault)
    }
  }
  io.println(
    string.pad_end(stage, 34, " ")
    <> string.pad_start(int.to_string(ms), 5, " ")
    <> " ms  "
    <> string.inspect(answer),
  )
  let assert True = answer == expected as string.inspect(#(stage, answer))
  let assert True = over <= slack as late(stage, ms, over)
  Nil
}

fn late(stage: String, ms: Int, over: Int) -> String {
  stage
  <> ": "
  <> int.to_string(ms)
  <> " ms, and the program ran for "
  <> int.to_string(over)
  <> " ms of them after the limit"
}

/// Do the work, and tell how many milliseconds it took and how many of those
/// after `free` this program ran for.
///
/// A busy machine lets the whole program wait, and then a call ends late
/// whatever Shire does. So a process beside the call wakes every 5 ms and
/// counts at most 10 ms for each time. On a machine that keeps up this is the
/// time on the clock. Both run on one thread: with more, the system can hold
/// back the call's thread alone, and the process beside it does not notice.
fn timed(free: Int, work: fn() -> a) -> #(a, Int, Int) {
  let ready = process.new_subject()
  let counted = process.new_subject()
  let from = micros()
  process.spawn(fn() {
    let halt = process.new_subject()
    process.send(ready, halt)
    process.send(counted, beyond(halt, from + free * 1000, micros(), 0))
  })
  let assert Ok(halt) = process.receive(ready, 5000)
  let answer = work()
  let ms = { micros() - from } / 1000
  process.send(halt, Nil)
  let assert Ok(over) = process.receive(counted, 5000)
  #(answer, ms, over / 1000)
}

fn beyond(halt: process.Subject(Nil), after: Int, last: Int, sum: Int) -> Int {
  let halted = process.receive(halt, 5)
  let now = micros()
  let sum = sum + int.clamp(now - int.max(last, after), 0, 10_000)
  case halted {
    Ok(Nil) -> sum
    Error(Nil) -> beyond(halt, after, now, sum)
  }
}

/// Wait until the machine gives what this test needs.
fn keeps_up(on: Bench, tried: Int) -> Nil {
  let id = "warm" <> int.to_string(tried)
  let #(answer, ms, _) = {
    use <- timed(0)
    credit(on, 10_000, id, "warm")
  }
  let assert Ok(_) = answer
  case ms <= quick {
    True -> Nil
    False -> {
      let assert True = tried < 100
        as {
          "this machine is too busy to test a limit of 1 s: a credit with nothing in its way took "
          <> int.to_string(ms)
          <> " ms"
        }
      process.sleep(500)
      keeps_up(on, tried + 1)
    }
  }
}

fn receipts(on: Bench, id: String) -> Int {
  s.scalar(
    on.look,
    "SELECT count(*) FROM bank.shire_journal WHERE id = 'input:" <> id <> "'",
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

/// Hold what the statement takes, in another process, until the function that
/// this returns is called.
fn holding(db: pog.Connection, statement: String) -> fn() -> Nil {
  let held = process.new_subject()
  let gone = process.new_subject()
  process.spawn(fn() {
    let release = process.new_subject()
    let assert Ok(Nil) =
      pog.transaction(db, fn(tx) {
        sql(tx, statement)
        process.send(held, release)
        let assert Ok(Nil) = process.receive(release, 60_000)
        Ok(Nil)
      })
    process.send(gone, Nil)
  })
  let assert Ok(release) = process.receive(held, 5000)
  fn() {
    process.send(release, Nil)
    let assert Ok(Nil) = process.receive(gone, 5000)
    Nil
  }
}

/// Close the gate that `wait` and `queue` stop at.
fn closed(on: Bench) -> fn() -> Nil {
  holding(on.other, "SELECT 1 FROM pg_advisory_xact_lock(7)")
}

/// What a trigger does: say that the turn is there, and wait for the gate. It
/// asks again and again, because Shire limits the wait for a lock.
const wait =
  "PERFORM pg_advisory_xact_lock_shared(8);
  WHILE NOT pg_try_advisory_xact_lock_shared(7) LOOP
    PERFORM pg_sleep(0.01);
  END LOOP;"

/// Until this many turns wait in the trigger.
fn waiting(on: Bench, turns: Int) -> Nil {
  s.until(
    fn() {
      s.scalar(
        on.look,
        "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = 8",
      )
      == turns
    },
    5000,
    int.to_string(turns) <> " turns at the gate",
  )
}

/// Take every connection of the pool until the gate opens.
fn taken(on: Bench) -> List(process.Subject(Nil)) {
  let busy =
    list.map(list.repeat(Nil, 16), fn(_) {
      background(fn() {
        sql(on.mine, "SELECT 1 FROM pg_advisory_xact_lock_shared(7)")
      })
    })
  s.until(
    fn() {
      s.scalar(
        on.look,
        "SELECT count(*) FROM pg_locks
        WHERE locktype = 'advisory' AND objid = 7 AND NOT granted",
      )
      == 16
    },
    5000,
    "16 connections at the gate",
  )
  busy
}

fn done(all: List(process.Subject(a))) -> List(a) {
  use one <- list.map(all)
  let assert Ok(answer) = process.receive(one, 20_000)
  answer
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
  // Once the pool has replaced what the case before broke.
  process.sleep(300)
  let _ =
    done(
      list.map(list.repeat(Nil, 16), fn(_) {
        background(fn() { sql(on.mine, "SELECT 1 FROM pg_sleep(0.05)") })
      }),
    )
  s.until(
    fn() {
      s.scalar(
        on.look,
        "SELECT count(*) FROM pg_stat_activity WHERE state LIKE 'idle in%'",
      )
      == 0
    },
    5000,
    "no session left in a transaction",
  )
}

@external(erlang, "patience_ffi", "one_thread")
fn one_thread() -> Nil

pub fn main() -> Nil {
  one_thread()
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
  keeps_up(on, 1)
  meets(on, "nothing in the way", "quiet", "b", Ok(Nil))

  // The instance's queue: an earlier turn of the account is at work.
  obstructed(on, write, wait)
  let open = closed(on)
  let first = background(fn() { credit(on, 10_000, "holder", "c") })
  waiting(on, 1)
  meets(on, "the instance's queue", "instance", "c", Error(error.Busy))
  open()
  let assert [Ok(_)] = done([first])

  // The context's places: eight turns at a time, on other accounts.
  let open = closed(on)
  let crowd =
    list.index_map(list.repeat(Nil, 16), fn(_, i) {
      let id = "crowd" <> int.to_string(i)
      background(fn() { credit(on, 60_000, id, id) })
    })
  waiting(on, 8)
  meets(on, "the context's places", "place", "d", Error(error.Busy))
  open()
  let assert True = list.all(done(crowd), result.is_ok)

  // One statement that takes too long.
  let open = closed(on)
  meets(on, "a statement", "statement", "e", Error(error.Busy))
  open()
  clear(on)
  healthy(on)
  settles(on, "instance", "c", 1)
  settles(on, "place", "d", 0)
  settles(on, "statement", "e", 0)

  // The pool.
  let open = closed(on)
  let busy = taken(on)
  meets(on, "a connection", "connection", "f", Error(error.Busy))
  open()
  let _ = done(busy)
  healthy(on)
  settles(on, "connection", "f", 0)

  // A lock, tried again and again.
  let release =
    holding(on.other, "SELECT FROM bank.accounts WHERE id = 'a' FOR UPDATE")
  meets(on, "a lock", "lock", "a", Error(error.Busy))
  // A receipt answers beside it.
  meets(on, "a lock, with a receipt", "open", "a", Ok(Nil))
  release()
  settles(on, "lock", "a", 1)

  // Conflicts and their pauses.
  obstructed(on, write, "RAISE serialization_failure;")
  meets(on, "conflicts and pauses", "retry", "g", Error(error.Busy))
  clear(on)
  settles(on, "retry", "g", 0)

  // A COMMIT that waits: it goes through after the caller has gone.
  obstructed(on, at_commit, wait)
  let open = closed(on)
  meets(on, "COMMIT", "commit", "h", Error(error.Uncertain))
  let assert 0 = receipts(on, "commit")
  open()
  committed(on, "commit")
  deadlines(on)
  clear(on)
  healthy(on)
  settles(on, "commit", "h", 0)

  // The same, sent again while the first COMMIT is still at work.
  obstructed(on, at_commit, wait)
  let open = closed(on)
  meets(on, "COMMIT, again", "again", "i", Error(error.Uncertain))
  meets(on, "its ID, while it still commits", "again", "i", Error(error.Busy))
  open()
  committed(on, "again")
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

fn committed(on: Bench, id: String) -> Nil {
  s.until(fn() { receipts(on, id) == 1 }, 5000, id <> " committed")
}

@external(erlang, "shire_ffi", "with_connection")
fn with_connection(
  pool: pog.Connection,
  until: Int,
  work: fn(pog.Connection) -> a,
) -> Result(a, Nil)

/// What ends a COMMIT that waits: the driver's deadline, and nothing else. The
/// control has a late one, and the server's own limit does not end it.
fn deadlines(on: Bench) -> Nil {
  let commit = fn(id, deadline) {
    use <- timed(limit)
    use conn <- with_connection(on.mine, clock() + deadline)
    use tx <- pog.transaction(conn)
    sql(tx, "SET LOCAL statement_timeout = 900")
    sql(tx, "INSERT INTO bank.accounts VALUES ('" <> id <> "', 1)")
    Ok(Nil)
  }
  let open = closed(on)
  let assert #(Ok(Error(_)), ms, over) = commit("deadline", limit)
  let assert True = over <= slack as late("the driver's deadline", ms, over)
  open()
  waiting(on, 0)
  let open = closed(on)
  let last = background(fn() { commit("late deadline", limit + 9000) })
  waiting(on, 1)
  process.sleep(3000)
  open()
  let assert [#(Ok(Ok(Nil)), long, _)] = done([last])
  let assert True = long > 2900 as int.to_string(long)
  io.println(
    "a driver's deadline ended COMMIT after "
    <> int.to_string(ms)
    <> " ms; CONTROL, a late one let it take "
    <> int.to_string(long)
    <> " ms, past a statement_timeout of 900 ms",
  )
}

@external(erlang, "shire_ffi", "clock")
fn clock() -> Int

/// Thirty callers killed in a queue. The next one is served at once when the
/// obstacle has gone.
fn abandoned(on: Bench) -> Nil {
  obstructed(on, write, wait)
  let queued = fn(stage, hold: fn() -> fn() -> Nil, key: fn(Int) -> String) {
    let open = closed(on)
    let finished = hold()
    let callers =
      list.index_map(list.repeat(Nil, 30), fn(_, i) {
        process.spawn_unlinked(fn() {
          credit(on, 20_000, stage <> int.to_string(i), key(i))
        })
      })
    process.sleep(200)
    list.each(callers, process.kill)
    open()
    finished()
    let #(answer, ms, ran) = {
      use <- timed(0)
      credit(on, limit, stage <> "after", key(0))
    }
    let assert Ok(_) = answer
    io.println(
      "after 30 callers killed, " <> stage <> ": " <> int.to_string(ms) <> " ms",
    )
    let assert True = ran < 200 as late(stage, ms, ran)
    let assert True =
      list.all(list.index_map(callers, fn(_, i) { i }), fn(i) {
        receipts(on, stage <> int.to_string(i)) == 0
      })
      as stage
    healthy(on)
  }
  queued(
    "instance",
    fn() {
      let first = background(fn() { credit(on, 10_000, "long1", "l") })
      waiting(on, 1)
      fn() {
        let assert [Ok(_)] = done([first])
        Nil
      }
    },
    fn(_) { "l" },
  )
  queued(
    "pool",
    fn() {
      let busy = taken(on)
      fn() {
        let _ = done(busy)
        Nil
      }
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
  let store =
    installed.open(app.program, pool)
    |> runtime.within(duration.milliseconds(limit))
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
