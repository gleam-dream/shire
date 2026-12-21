//// These fixtures alone use raw SQL, against a disposable cluster. The
//// barrier waits for PostgreSQL to report actual lock waiters.

import billing
import booking
import folio/data
import folio/error
import folio/runtime
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{None}
import installed
import mapped_bank as bank
import pog
import roster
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
      "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type='Lock' AND query LIKE 'INSERT INTO \""
        <> table
        <> "\"%'",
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

fn empty_range(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  let app = booking.app("racing")
  let assert Ok(s) = installed.store(app.program, name)
  let assert Ok(_) = runtime.submit(s, "open", app.room, #("r", 1))
  let replies =
    behind(pool, "racing.holds", fn() {
      let replies =
        list.map(["a", "b"], fn(id) {
          start(fn() {
            runtime.submit(s, id, app.booking, booking.Hold("r", id))
          })
        })
      blocked(pool, "holds", 2, 200)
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
  let assert Ok([_]) =
    runtime.inspect(s, data.all(data.within(app.reservations, "r")))
  // The notice is due with the turn, the expiry ten milliseconds later.
  let assert [w, t] = timing.ready(s, 2, 20)
  let assert 10 = runtime.due(t) - runtime.due(w)
  let workers =
    list.map(list.repeat(w, 24), fn(w) { start(fn() { runtime.deliver(s, w) }) })
  list.each(workers, fn(worker) {
    let assert Ok(_) = wait(worker)
    Nil
  })
  let assert Ok([#(_, 1)]) = runtime.inspect(s, data.all(app.counts))
  io.println(
    "Two empty-range readers, one winner, one refusal, no precommit effects, 24 duplicate deliveries applied once",
  )
}

fn pin(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  let app = booking.app("pinned")
  let assert Ok(s) = installed.store(app.program, name)
  let assert Ok(_) = runtime.submit(s, "open", app.room, #("r", 1))
  let #(hold, close) =
    behind(pool, "pinned.holds", fn() {
      let first =
        start(fn() {
          runtime.submit(s, "hold", app.booking, booking.Hold("r", "a"))
        })
      blocked(pool, "holds", 1, 200)
      let second =
        start(fn() { runtime.submit(s, "close", app.room, #("r", 0)) })
      blocked(pool, "rooms", 1, 200)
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
  let app = bank.bank("damage")
  let assert Ok(s) = installed.store(app.program, name)
  let assert Ok(_) = runtime.submit(s, "known", app.credit, #("a", 10))
  sql(pool, "UPDATE damage.balances SET value='bad' WHERE item='a'")
  let assert Error(error.Corrupt("balances")) =
    runtime.submit(s, "broken", app.credit, #("a", 1))
  let assert Ok(None) = runtime.audit(s, "broken")
  let assert Ok(#(_, runtime.Accepted(10))) =
    runtime.submit(s, "known", app.credit, #("a", 10))
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(s, "healthy", app.credit, #("b", 1))
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "known")
  io.println(
    "Bad data stopped its reader. Unrelated keys, receipts and journal replay remained available",
  )
}

fn deferred(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  // Holds outlast the check, so only the notice ever becomes due.
  let app = booking.holding("interrupted", 60_000)
  let assert Ok(s) = installed.store(app.program, name)
  let assert Ok(_) = runtime.submit(s, "open", app.room, #("r", 1))
  sql(pool, "CREATE SEQUENCE interrupted.tries")
  sql(
    pool,
    "CREATE FUNCTION interrupted.fail() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM nextval('interrupted.tries'); RAISE EXCEPTION 'conflict' USING ERRCODE='40001'; END $$",
  )
  let trigger =
    "CREATE CONSTRAINT TRIGGER abort AFTER INSERT ON interrupted.folio_journal DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION interrupted.fail()"
  sql(pool, trigger)
  let assert Error(error.Busy) =
    runtime.submit(s, "go", app.booking, booking.Hold("r", "b"))
  let assert 5 = scalar(pool, "SELECT last_value FROM interrupted.tries")
  let assert Ok([]) =
    runtime.inspect(s, data.all(data.within(app.reservations, "r")))
  // Neither the notice nor the expiry a minute out survived a failed commit.
  let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(s)
  let assert Ok(None) = runtime.audit(s, "go")
  sql(pool, "DROP TRIGGER abort ON interrupted.folio_journal")
  let assert Ok(#(_, runtime.Owed)) =
    runtime.submit(s, "go", app.booking, booking.Hold("r", "b"))
  let assert Ok([work]) = runtime.ready(s, 10)
  // The notice is due; the expiry is the one future item.
  let assert Ok(runtime.Backlog(pending: 2, due: 1, ..)) = runtime.backlog(s)
  sql(pool, trigger)
  let assert Error(error.Busy) = runtime.deliver(s, work)
  let assert Ok([same]) = runtime.ready(s, 10)
  let assert True = same == work
  let assert Ok(runtime.Backlog(pending: 2, due: 1, ..)) = runtime.backlog(s)
  let assert Ok([]) = runtime.inspect(s, data.all(app.counts))
  sql(pool, "DROP TRIGGER abort ON interrupted.folio_journal")
  let assert Ok(_) = runtime.deliver(s, work)
  let assert Ok(runtime.Backlog(pending: 1, due: 0, ..)) = runtime.backlog(s)
  io.println(
    "Ten failed commits rolled back rows, effects, receipts and delivery acknowledgements",
  )
}

fn collision(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  let app = bank.bank("collision")
  let assert Ok(s) = installed.store(app.program, name)
  let replies =
    behind(pool, "collision.balances", fn() {
      let jobs =
        list.map(["a", "b"], fn(id) {
          start(fn() { runtime.submit(s, "same", app.credit, #(id, 100)) })
        })
      blocked(pool, "balances", 2, 200)
      jobs
    })
  let results = list.map(replies, wait)
  let assert True = list.contains(results, Error(error.ReusedId))
  let assert Ok([#(_, 100)]) = runtime.inspect(s, data.all(app.balances))
  io.println(
    "Concurrent reuse of an ID with different payloads committed only one credit",
  )
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  mapped_race(pool)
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
  let pool = pog.named_connection(name)
  let app = roster.roster("shift")
  let assert Ok(store) = installed.store(app.program, name)
  let s = roster.prepare(store, app)
  let workers =
    behind(pool, "shift.roster", fn() {
      let jobs =
        list.map(["a", "b"], fn(id) {
          start(fn() { runtime.submit(s, id, app.change, #(id, 0)) })
        })
      blocked(pool, "roster", 2, 200)
      jobs
    })
  let results =
    list.map(workers, fn(job) {
      let assert Ok(#(_, answer)) = wait(job)
      answer
    })
  let assert True = list.contains(results, runtime.Accepted(Nil))
  let assert True = list.contains(results, runtime.Refused("last person"))
  let assert Ok(rows) = runtime.inspect(s, data.all(app.members))
  let assert [#(_, 1)] = list.filter(rows, fn(pair) { pair.1 == 1 })
  io.println("Write skew across independent rows kept the last person on duty")
}

fn poison(name: process.Name(pog.Message)) -> Nil {
  // Holds outlast the check, so only the notices ever become due.
  let app = booking.holding("poison", 60_000)
  let pool = pog.named_connection(name)
  let assert Ok(s) = installed.store(app.program, name)
  let assert Ok(_) = runtime.submit(s, "a", app.room, #("room_a", 1))
  let assert Ok(_) = runtime.submit(s, "b", app.room, #("room_b", 1))
  let assert Ok(_) =
    runtime.submit(s, "first", app.booking, booking.Hold("room_a", "sick"))
  let assert Ok(_) =
    runtime.submit(s, "next", app.booking, booking.Hold("room_b", "healthy"))
  sql(pool, "INSERT INTO poison.notices VALUES ('','sick','bad')")
  // Deliver the due items in order: the poisoned one fails, the next
  // still goes through.
  let assert Ok([sick, ticket]) = runtime.ready(s, 2)
  let assert Error(error.Corrupt("notices")) = runtime.deliver(s, sick)
  let assert Ok(#(_, _)) = runtime.deliver(s, ticket)
  let assert Ok(runtime.Reproduced) = runtime.replay_delivery(s, ticket)
  let assert Ok([_]) = runtime.ready(s, 2)
  sql(pool, "UPDATE poison.notices SET value='0' WHERE item='sick'")
  let assert Ok([sick]) = runtime.ready(s, 2)
  let assert Ok(#(_, _)) = runtime.deliver(s, sick)
  let assert Ok([#("healthy", 1), #("sick", 1)]) =
    runtime.inspect(s, data.all(app.counts))
  io.println(
    "Delivery advanced past a poisoned item and recovered it after repair",
  )
}

fn killed(name: process.Name(pog.Message)) -> Nil {
  let app = bank.bank("killed")
  let pool = pog.named_connection(name)
  let assert Ok(s) = installed.store(app.program, name)
  let reply =
    behind(pool, "killed.balances", fn() {
      let pid =
        process.spawn_unlinked(fn() {
          runtime.submit(s, "original", app.credit, #("a", 5))
        })
      blocked(pool, "balances", 1, 200)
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
  let app = bank.bank("network")
  let assert Ok(s) = installed.store(app.program, name)
  let result =
    behind(pool, "network.balances", fn() {
      let job =
        start(fn() { runtime.submit(s, "network", app.credit, #("a", 10)) })
      blocked(pool, "balances", 1, 200)
      let pid =
        scalar(
          pool,
          "SELECT pid FROM pg_stat_activity WHERE datname=current_database() AND wait_event_type='Lock' AND query LIKE 'INSERT INTO \"balances\"%'",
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
  let assert Ok([#("a", 10)]) = runtime.inspect(s, data.all(app.balances))
  list.each(list.repeat(Nil, 40), fn(_) {
    let assert Ok([#("a", 10)]) = runtime.inspect(s, data.all(app.balances))
    Nil
  })
  io.println("Terminating the waiting database session allowed safe redelivery")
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
  let app = bank.bank("cut_commit")
  let assert Ok(store) = installed.store(app.program, name)
  sql(
    admin,
    "CREATE FUNCTION cut_commit.pause() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_sleep(3); RETURN NEW; END $$",
  )
  sql(
    admin,
    "CREATE CONSTRAINT TRIGGER pause AFTER INSERT ON cut_commit.folio_journal DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION cut_commit.pause()",
  )
  let job =
    start(fn() { runtime.submit(store, "original", app.credit, #("x", 3)) })
  committing(admin, 200)
  let assert Error(error.Uncertain) = wait(job)
  sql(admin, "DROP TRIGGER pause ON cut_commit.folio_journal")
  let assert Ok(#(_, runtime.Accepted(3))) =
    runtime.submit(store, "original", app.credit, #("x", 3))
  let assert Ok([#("x", 3)]) = runtime.inspect(store, data.all(app.balances))
  io.println(
    "Disconnect during COMMIT returned Uncertain. The same ID settled once",
  )
}

fn lock_order(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  let app = bank.bank("ordered")
  let assert Ok(s) = installed.store(app.program, name)
  let assert Ok(_) = runtime.submit(s, "a", app.credit, #("a", 10))
  let assert Ok(_) = runtime.submit(s, "b", app.credit, #("b", 10))
  // The command proposes b then a. Hold a and prove it waits there
  // before taking b, without assuming a particular execution time.
  let assert Ok(job) =
    pog.transaction(pool, fn(conn) {
      sql(conn, "SELECT item FROM ordered.balances WHERE item='a' FOR UPDATE")
      let job =
        start(fn() { runtime.submit(s, "reverse", app.move, #("b", #("a", 5))) })
      blocked(pool, "balances", 1, 200)
      sql(
        conn,
        "SELECT item FROM ordered.balances WHERE item='b' FOR UPDATE NOWAIT",
      )
      Ok(job)
    })
  let assert Ok(#(_, runtime.Accepted(5))) = wait(job)
  let assert Ok([#("a", 15), #("b", 5)]) =
    runtime.inspect(s, data.all(app.balances))
  io.println(
    "A reverse transfer waited for the first canonical row before touching the second",
  )
}

// Force both writers to read the old title and status. A trigger rejects
// any UPDATE that lists cents, even if the value would have stayed equal.
fn mapped_race(name: process.Name(pog.Message)) -> Nil {
  let pool = pog.named_connection(name)
  let a = billing.app("mapped_race")
  let assert Ok(db) = installed.store(a.program, name)
  let assert Ok(_) =
    runtime.submit(db, "issued", a.issue, #("c", #("i", #("old", 120))))
  sql(
    pool,
    "CREATE FUNCTION mapped_race.no_amount_update() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'rewrote an unrelated column'; END $$",
  )
  sql(
    pool,
    "CREATE TRIGGER immutable_amount BEFORE UPDATE OF cents ON mapped_race.invoices FOR EACH ROW EXECUTE FUNCTION mapped_race.no_amount_update()",
  )
  let assert Ok(#(pay, edit)) =
    pog.transaction(pool, fn(conn) {
      sql(
        conn,
        "SELECT invoice_id FROM mapped_race.invoices WHERE customer_id='c' AND invoice_id='i' FOR UPDATE",
      )
      let pay = start(fn() { runtime.submit(db, "pay", a.pay, #("c", "i")) })
      let edit =
        start(fn() {
          runtime.submit(db, "rename", a.rename, #("c", #("i", "new")))
        })
      waiting_updates(pool, 200)
      Ok(#(pay, edit))
    })
  let assert Ok(#(_, runtime.Accepted(#(title, 0)))) = wait(pay)
  let assert Ok(#(_, runtime.Accepted(paid))) = wait(edit)
  let assert True =
    #(title, paid) == #("old", True) || #(title, paid) == #("new", False)
  let assert Ok([#("i", billing.Line("new", 120, billing.Paid))]) =
    runtime.inspect(db, data.all(data.within(a.invoices, "c")))
  let assert Ok(1) =
    runtime.inspect(db, data.count(data.within(a.invoices, "c")))
  let assert Ok(1) = runtime.inspect(db, data.count(a.balances))
  let assert Error(error.ReadLimit("invoices", 0)) =
    runtime.inspect(db, data.at_most(data.within(a.invoices, "c"), 0))
  let assert Ok([#("c", 0)]) = runtime.inspect(db, data.all(a.balances))
  let assert 120 =
    scalar(
      pool,
      "SELECT sum(i.cents)::int FROM mapped_race.invoices i JOIN mapped_race.customers c USING (customer_id) WHERE i.paid AND c.balance_cents=0",
    )
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "pay")
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "rename")
  io.println(
    "Concurrent title and payment changes survived without updating the amount",
  )
}

fn waiting_updates(pool: pog.Connection, remaining: Int) -> Nil {
  let assert True = remaining > 0
  let waiting =
    scalar(
      pool,
      "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type='Lock' AND query LIKE 'UPDATE \"invoices\"%'",
    )
  case waiting {
    2 -> Nil
    _ -> {
      process.sleep(2)
      waiting_updates(pool, remaining - 1)
    }
  }
}
