//// These fixtures alone use raw SQL, against a disposable cluster. The
//// barrier waits for PostgreSQL to report actual lock waiters.

import bank
import bank/sql as bank_sql
import billing
import booking
import check
import folio/error
import folio/port.{type Postgres}
import folio/runtime
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import installed
import pog
import roster
import roster/sql as roster_sql
import timing

fn sql(pool: pog.Connection, statement: String) -> Nil {
  let assert Ok(_) = pog.execute(pog.query(statement), pool)
  Nil
}

fn scalar(pool: pog.Connection, statement: String) -> Int {
  let assert Ok(pog.Returned(rows: [n], ..)) =
    pog.query(statement)
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(pool)
  n
}

fn blocked(pool: pog.Connection, table: String, n: Int, remaining: Int) -> Nil {
  let assert True = remaining > 0
  let waiting =
    scalar(
      pool,
      "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type='Lock' AND query LIKE '%INSERT INTO "
        <> table
        <> "%'",
    )
  case waiting >= n {
    True -> Nil
    False -> {
      process.sleep(2)
      blocked(pool, table, n, remaining - 1)
    }
  }
}

fn start(work: fn() -> a) -> process.Subject(a) {
  let answer = process.new_subject()
  process.spawn(fn() { process.send(answer, work()) })
  answer
}

fn wait(subject: process.Subject(a)) -> a {
  let assert Ok(a) = process.receive(subject, 12_000)
  a
}

fn behind(pool: pog.Connection, table: String, work: fn() -> a) -> a {
  let assert Ok(value) =
    pog.transaction(pool, fn(conn) {
      sql(conn, "LOCK TABLE " <> table <> " IN SHARE MODE")
      Ok(work())
    })
  value
}

/// An empty bank.
fn accounts(
  pool: process.Name(pog.Message),
) -> #(bank.Bank(Postgres), runtime.Store(Postgres)) {
  installed.emptied(pool, "bank")
  let assert Ok(app) = bank.new(bank.postgres())
  #(app, runtime.checked(installed.open(app.program, pool)))
}

/// An empty hotel, whose holds last `hold` milliseconds.
fn rooms(
  pool: process.Name(pog.Message),
  hold: Int,
) -> #(booking.App(Postgres), runtime.Store(Postgres)) {
  installed.emptied(pool, "booking")
  let app = booking.holding(booking.postgres(), hold)
  #(app, runtime.checked(installed.open(app.program, pool)))
}

fn empty_range(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  let #(app, s) = rooms(name, 10)
  let assert Ok(_) = runtime.submit(s, "open", app.room, #("r", True))
  let replies =
    behind(pool, "booking.holds", fn() {
      let replies =
        list.map(["a", "b"], fn(id) {
          start(fn() {
            runtime.submit(s, id, app.booking, booking.Hold("r", id))
          })
        })
      blocked(pool, "booking.holds", 2, 200)
      // Neither turn has committed, so no work exists yet, due or future.
      let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(s)
      replies
    })
  let answers =
    list.map(replies, fn(subject) {
      let assert Ok(#(_, answer)) = wait(subject)
      answer
    })
  let assert True = list.contains(answers, runtime.Owed)
  let assert True = list.contains(answers, runtime.Refused(booking.Busy))
  let assert 1 = dict.size(booking.stored(name).holds)
  // The notice is due with the turn, the expiry ten milliseconds later.
  let assert [w, t] = timing.ready(s, 2, 20)
  assert timestamp.difference(runtime.due(w), runtime.due(t))
    == duration.milliseconds(10)
  let workers =
    list.map(list.repeat(w, 24), fn(w) { start(fn() { runtime.deliver(s, w) }) })
  list.each(workers, fn(worker) {
    let assert Ok(_) = wait(worker)
    Nil
  })
  let assert [#(_, 1)] = dict.to_list(booking.stored(name).notices)
  io.println(
    "Two empty-range readers, one winner, one refusal, no precommit effects, 24 duplicate deliveries applied once",
  )
}

fn pin(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  let #(app, s) = rooms(name, 10)
  let assert Ok(_) = runtime.submit(s, "open", app.room, #("r", True))
  let #(hold, close) =
    behind(pool, "booking.holds", fn() {
      let first =
        start(fn() {
          runtime.submit(s, "hold", app.booking, booking.Hold("r", "a"))
        })
      blocked(pool, "booking.holds", 1, 200)
      let second =
        start(fn() { runtime.submit(s, "close", app.room, #("r", False)) })
      blocked(pool, "booking.rooms", 1, 200)
      #(first, second)
    })
  let assert Ok(#(_, runtime.Owed)) = wait(hold)
  let assert Ok(#(_, runtime.Accepted(Nil))) = wait(close)
  let assert Ok(#(_, runtime.Refused(booking.Closed))) =
    runtime.submit(s, "late", app.booking, booking.Hold("r", "b"))
  io.println("A protected room stayed open through the booking commit")
}

fn corrupt(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  let #(app, s) = accounts(name)
  let assert Ok(_) = runtime.submit(s, "known", app.credit, #("a", 10))
  let assert Ok(_) = runtime.submit(s, "sent", app.move, #("a", #("c", 4)))
  sql(pool, "ALTER TABLE bank.accounts ALTER balance DROP NOT NULL")
  sql(pool, "UPDATE bank.accounts SET balance=NULL WHERE id='a'")
  let assert Error(error.Corrupt("sql row")) =
    runtime.submit(s, "broken", app.credit, #("a", 1))
  let assert Ok(None) = runtime.audit(s, "broken")
  let assert Ok(#(_, runtime.Accepted(10))) =
    runtime.submit(s, "known", app.credit, #("a", 10))
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(s, "healthy", app.credit, #("b", 1))
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "sent")
  sql(pool, "UPDATE bank.accounts SET balance=6 WHERE id='a'")
  sql(pool, "ALTER TABLE bank.accounts ALTER balance SET NOT NULL")
  io.println(
    "Bad data stopped its reader. Unrelated keys, receipts and journal replay remained available",
  )
}

@external(erlang, "check_ffi", "micros")
fn micros() -> Int

/// This ends with `Busy`. A limit that comes while COMMIT is outstanding gives
/// `Uncertain`, and then it is called again, as a caller would.
fn busy(tries: Int, call: fn() -> Result(a, error.Fault)) -> Nil {
  case call() {
    Error(error.Uncertain) if tries > 1 -> busy(tries - 1, call)
    answer -> {
      let assert Error(error.Busy) = answer
      Nil
    }
  }
}

fn deferred(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  // Holds outlast the check, so only the notice ever becomes due.
  let #(app, s) = rooms(name, 60_000)
  let assert Ok(_) = runtime.submit(s, "open", app.room, #("r", True))
  sql(pool, "CREATE SCHEMA faulty")
  sql(pool, "CREATE SEQUENCE faulty.tries")
  sql(
    pool,
    "CREATE FUNCTION faulty.fail() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM nextval('faulty.tries'); RAISE EXCEPTION 'conflict' USING ERRCODE='40001'; END $$",
  )
  let trigger =
    "CREATE CONSTRAINT TRIGGER abort AFTER INSERT ON booking.folio_journal DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION faulty.fail()"
  sql(pool, trigger)
  // A conflict is tried again until the limit.
  let limited = runtime.within(s, duration.milliseconds(1000))
  busy(5, fn() {
    let from = micros()
    let answer =
      runtime.submit(limited, "go", app.booking, booking.Hold("r", "b"))
    let assert True = micros() - from < 1_100_000
    answer
  })
  let assert True = scalar(pool, "SELECT last_value FROM faulty.tries") > 5
  let assert True = dict.is_empty(booking.stored(name).holds)
  // Neither the notice nor the expiry a minute out survived a failed commit.
  let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(s)
  let assert Ok(None) = runtime.audit(s, "go")
  sql(pool, "DROP TRIGGER abort ON booking.folio_journal")
  let assert Ok(#(_, runtime.Owed)) =
    runtime.submit(s, "go", app.booking, booking.Hold("r", "b"))
  let assert Ok([work]) = runtime.ready(s, 10)
  // The notice is due; the expiry is the one future item.
  let assert Ok(runtime.Backlog(pending: 2, due: 1, ..)) = runtime.backlog(s)
  sql(pool, trigger)
  busy(5, fn() { runtime.deliver(limited, work) })
  let assert Ok([same]) = runtime.ready(s, 10)
  let assert True = same == work
  let assert Ok(runtime.Backlog(pending: 2, due: 1, ..)) = runtime.backlog(s)
  let assert True = dict.is_empty(booking.stored(name).notices)
  sql(pool, "DROP TRIGGER abort ON booking.folio_journal")
  let assert Ok(_) = runtime.deliver(s, work)
  let assert Ok(runtime.Backlog(pending: 1, due: 0, ..)) = runtime.backlog(s)
  io.println(
    "Commits that failed until the limit rolled back rows, effects, receipts and delivery acknowledgements",
  )
}

fn collision(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  let #(app, s) = accounts(name)
  let replies =
    behind(pool, "bank.accounts", fn() {
      let jobs =
        list.map(["a", "b"], fn(id) {
          start(fn() { runtime.submit(s, "same", app.credit, #(id, 100)) })
        })
      blocked(pool, "bank.accounts", 2, 200)
      jobs
    })
  let results = list.map(replies, wait)
  let assert True = list.contains(results, Error(error.ReusedId))
  let assert [#(_, 100)] = dict.to_list(bank.stored(name).balances)
  io.println(
    "Concurrent reuse of an ID with different payloads committed only one credit",
  )
}

pub fn main() -> Nil {
  let pool = check.connect()
  column_race(pool)
  lock_order(pool)
  killed(pool)
  poison(pool)
  write_skew(pool)
  empty_range(pool)
  pin(pool)
  corrupt(pool)
  deferred(pool)
  collision(pool)
}

fn write_skew(name: process.Name(pog.Message)) -> Nil {
  let assert [_] = both_leave(name, roster.postgres())
  // Control: counted on another connection, outside the turn, both leave.
  let outside = fn(db) {
    port.one(db, fn(_) { roster_sql.on_duty(pog.named_connection(name)) })
    |> result.map(fn(row) { row.people })
  }
  let assert [] = both_leave(name, roster.counting(outside))
  io.println("Write skew across independent rows kept the last person on duty")
}

/// Two people on duty leave at once. Who stayed because of the other.
fn both_leave(
  name: process.Name(pog.Message),
  port: roster.ChangePort(Postgres),
) -> List(String) {
  let pool = pog.named_connection(name)
  installed.emptied(name, "roster")
  installed.spread(name, "roster")
  let assert Ok(app) = roster.new(port)
  let s =
    installed.open(app.program, name) |> runtime.checked |> roster.prepare(app)
  let workers =
    behind(pool, "roster.members", fn() {
      let jobs =
        list.map([#("early", "a"), #("very late", "b")], fn(leave) {
          start(fn() {
            runtime.submit(s, leave.0, app.change, #(leave.1, False))
          })
        })
      waiting(pool, "INSERT INTO roster.members", 2, 200)
      jobs
    })
  let refused =
    list.filter_map(workers, fn(job) {
      case wait(job) {
        Ok(#(_, runtime.Refused("last person" as reason))) -> Ok(reason)
        answer -> {
          let assert Ok(#(_, runtime.Accepted(Nil))) = answer
          Error(Nil)
        }
      }
    })
  let assert True = runtime.read(s, roster.people) == Ok(list.length(refused))
  refused
}

fn poison(name: process.Name(pog.Message)) -> Nil {
  // Holds outlast the check, so only the notices ever become due.
  let #(app, s) = rooms(name, 60_000)
  let pool = pog.named_connection(name)
  let assert Ok(_) = runtime.submit(s, "a", app.room, #("room_a", True))
  let assert Ok(_) = runtime.submit(s, "b", app.room, #("room_b", True))
  let assert Ok(_) =
    runtime.submit(s, "first", app.booking, booking.Hold("room_a", "sick"))
  let assert Ok(_) =
    runtime.submit(s, "next", app.booking, booking.Hold("room_b", "healthy"))
  sql(pool, "ALTER TABLE booking.notices ALTER sent DROP NOT NULL")
  sql(pool, "INSERT INTO booking.notices (guest, sent) VALUES ('sick', NULL)")
  // Deliver the due items in order: the poisoned one fails, the next
  // still goes through.
  let assert Ok([sick, ticket]) = runtime.ready(s, 2)
  let assert Error(error.Corrupt("sql row")) = runtime.deliver(s, sick)
  let assert Ok(#(_, _)) = runtime.deliver(s, ticket)
  let assert Ok(runtime.Reproduced) =
    runtime.replay_delivery(s, runtime.id(ticket))
  let assert Ok([_]) = runtime.ready(s, 2)
  sql(pool, "UPDATE booking.notices SET sent=0 WHERE guest='sick'")
  sql(pool, "ALTER TABLE booking.notices ALTER sent SET NOT NULL")
  let assert Ok([sick]) = runtime.ready(s, 2)
  let assert Ok(#(_, _)) = runtime.deliver(s, sick)
  let assert True =
    booking.stored(name).notices
    == dict.from_list([#("healthy", 1), #("sick", 1)])
  io.println(
    "Delivery advanced past a poisoned item and recovered it after repair",
  )
}

fn killed(name: process.Name(pog.Message)) -> Nil {
  let #(app, s) = accounts(name)
  let pool = pog.named_connection(name)
  let reply =
    behind(pool, "bank.accounts", fn() {
      let pid =
        process.spawn_unlinked(fn() {
          runtime.submit(s, "original", app.credit, #("a", 5))
        })
      blocked(pool, "bank.accounts", 1, 200)
      let waiting =
        start(fn() { runtime.submit(s, "second", app.credit, #("a", 10)) })
      process.send_abnormal_exit(pid, "interrupted during write")
      waiting
    })
  let assert Ok(#(_, runtime.Accepted(10))) = wait(reply)
  let assert Ok(None) = runtime.audit(s, "original")
  let assert Ok(#(_, runtime.Accepted(15))) =
    runtime.submit(s, "original", app.credit, #("a", 5))
  io.println(
    "A killed holder released its key and its interrupted request could run again",
  )
}

fn disconnect_one(pool: pog.Connection, pid: Int) -> Nil {
  let assert True = pid > 0
  let assert Ok(pog.Returned(rows: [True], ..)) =
    pog.query("SELECT pg_terminate_backend($1)")
    |> pog.parameter(pog.int(pid))
    |> pog.returning(decode.at([0], decode.bool))
    |> pog.execute(pool)
  Nil
}

pub fn disconnect(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  let #(app, s) = accounts(name)
  let result =
    behind(pool, "bank.accounts", fn() {
      let job =
        start(fn() { runtime.submit(s, "network", app.credit, #("a", 10)) })
      blocked(pool, "bank.accounts", 1, 200)
      let pid =
        scalar(
          pool,
          "SELECT pid FROM pg_stat_activity WHERE datname=current_database() AND wait_event_type='Lock' AND query LIKE '%INSERT INTO bank.accounts %'",
        )
      disconnect_one(pool, pid)
      job
    })
  let assert True = case wait(result) {
    Ok(#(_, runtime.Accepted(10)))
    | Error(error.Busy)
    | Error(error.Storage("57P01")) -> True
    _ -> False
  }
  let assert Ok(#(_, runtime.Accepted(10))) =
    runtime.submit(s, "network", app.credit, #("a", 10))
  list.each(list.repeat(Nil, 40), fn(_) {
    let assert Ok([bank_sql.AccountsRow("a", 10)]) = balances(s)
    Nil
  })
  io.println("Terminating the waiting database session allowed safe redelivery")
}

/// The bank's own query, which goes on to another connection where it meets
/// one that the server has closed.
fn balances(
  store: runtime.Store(Postgres),
) -> Result(List(bank_sql.AccountsRow), error.Fault) {
  use db <- runtime.read(store)
  port.rows(db, bank_sql.accounts)
}

fn committing(pool: pog.Connection, left: Int) -> Nil {
  let assert True = left > 0
  let n =
    scalar(
      pool,
      "SELECT coalesce(max(pid),0) FROM pg_stat_activity WHERE datname=current_database() AND wait_event='PgSleep' AND lower(query)='commit'",
    )
  case n {
    pid if pid > 0 -> disconnect_one(pool, pid)
    _ -> {
      process.sleep(5)
      committing(pool, left - 1)
    }
  }
}

pub fn cut_commit(
  name: process.Name(pog.Message),
  admin: pog.Connection,
) -> Nil {
  let #(app, store) = accounts(name)
  sql(admin, "CREATE SCHEMA cut_commit")
  sql(
    admin,
    "CREATE FUNCTION cut_commit.pause() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_sleep(3); RETURN NEW; END $$",
  )
  sql(
    admin,
    "CREATE CONSTRAINT TRIGGER pause AFTER INSERT ON bank.folio_journal DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION cut_commit.pause()",
  )
  let job =
    start(fn() { runtime.submit(store, "original", app.credit, #("x", 3)) })
  committing(admin, 200)
  let assert Error(error.Uncertain) = wait(job)
  sql(admin, "DROP TRIGGER pause ON bank.folio_journal")
  let assert Ok(#(_, runtime.Accepted(3))) =
    runtime.submit(store, "original", app.credit, #("x", 3))
  let assert Ok([bank_sql.AccountsRow("x", 3)]) = balances(store)
  io.println(
    "Disconnect during COMMIT returned Uncertain. The same ID settled once",
  )
}

fn lock_order(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  let #(app, s) = accounts(name)
  let assert Ok(_) = runtime.submit(s, "a", app.credit, #("a", 10))
  let assert Ok(_) = runtime.submit(s, "b", app.credit, #("b", 10))
  // The command names b then a. Hold a and prove the port waits there
  // before taking b, without assuming a particular execution time.
  let assert Ok(job) =
    pog.transaction(pool, fn(conn) {
      sql(conn, "SELECT FROM bank.accounts WHERE id='a' FOR UPDATE")
      let job =
        start(fn() { runtime.submit(s, "reverse", app.move, #("b", #("a", 5))) })
      blocked(pool, "bank.accounts", 1, 200)
      sql(conn, "SELECT FROM bank.accounts WHERE id='b' FOR UPDATE NOWAIT")
      Ok(job)
    })
  let assert Ok(#(_, runtime.Accepted(5))) = wait(job)
  let assert True =
    bank.stored(name).balances == dict.from_list([#("a", 15), #("b", 5)])
  io.println(
    "A reverse transfer waited for the first canonical row before touching the second",
  )
}

// Force both writers to read the old title and status. A trigger rejects
// any UPDATE that lists cents, even if the value would have stayed equal.
fn column_race(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  installed.emptied(name, "billing")
  let assert Ok(a) = billing.new(billing.postgres())
  let db = installed.open(a.program, name) |> runtime.checked
  let assert Ok(_) =
    runtime.submit(db, "issued", a.issue, #("c", #("i", #("old", 120))))
  sql(
    pool,
    "CREATE FUNCTION public.no_amount_update() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'rewrote an unrelated column'; END $$",
  )
  sql(
    pool,
    "CREATE TRIGGER immutable_amount BEFORE UPDATE OF cents ON billing.invoices FOR EACH ROW EXECUTE FUNCTION public.no_amount_update()",
  )
  let assert Ok(#(pay, edit)) =
    pog.transaction(pool, fn(conn) {
      sql(
        conn,
        "SELECT id FROM billing.invoices WHERE customer_id='c' AND id='i' FOR UPDATE",
      )
      let pay = start(fn() { runtime.submit(db, "pay", a.pay, #("c", "i")) })
      let edit =
        start(fn() {
          runtime.submit(db, "rename", a.rename, #("c", #("i", "new")))
        })
      waiting(pool, "UPDATE billing.invoices", 2, 200)
      Ok(#(pay, edit))
    })
  let assert Ok(#(_, runtime.Accepted(#(title, 0)))) = wait(pay)
  let assert Ok(#(_, runtime.Accepted(paid))) = wait(edit)
  let assert True =
    #(title, paid) == #("old", True) || #(title, paid) == #("new", False)
  let assert True =
    billing.stored(name)
    == billing.Books(
      balances: dict.from_list([#("c", 0)]),
      invoices: dict.from_list([
        #(#("c", "i"), billing.Line("new", 120, billing.Paid)),
      ]),
    )
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "pay")
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "rename")
  sql(pool, "DROP TRIGGER immutable_amount ON billing.invoices")
  io.println(
    "Concurrent title and payment changes survived without updating the amount",
  )
}

/// Wait until `n` sessions wait for a lock in a statement that starts so.
fn waiting(
  pool: pog.Connection,
  statement: String,
  n: Int,
  remaining: Int,
) -> Nil {
  let assert True = remaining > 0
  let found =
    scalar(
      pool,
      "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type='Lock' AND query LIKE '"
        <> statement
        <> "%'",
    )
  case found == n {
    True -> Nil
    False -> {
      process.sleep(2)
      waiting(pool, statement, n, remaining - 1)
    }
  }
}
