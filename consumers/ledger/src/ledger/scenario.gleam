//// One deterministic business scenario, run unchanged on the memory
//// reference store and on PostgreSQL.

import folio
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import ledger.{type Ledger}
import ledger/policy.{
  type Invoice, type Refusal, type Stage, Account, AccountExists,
  DuplicatePayment, NotOpen, OutOfStep, OverLimit, Overdue, PartiallyPaid,
  Reminded, Settled, UnknownAccount,
}
import ledger/wire.{
  Cancel, Collect, IssuedWithin, OpenAccount, Pay, Receipt, Released, Remind,
  SetLimit,
}

/// Every account's open total is within its limit.
pub fn within_limit(store: runtime.Store(m), app: Ledger, account: String) {
  let assert Ok(Some(Account(limit, _))) =
    runtime.inspect(store, app.account(account))
  let open = open_total(store, app, account)
  let assert True = open <= limit
    as { account <> " open " <> int.to_string(open) <> " > limit" }
  #(open, limit)
}

pub fn open_total(
  store: runtime.Store(m),
  app: Ledger,
  account: String,
) -> Int {
  let assert Ok(rows) = runtime.inspect(store, app.invoices(account))
  policy.open_total(list.map(rows, fn(row) { row.1 }))
}

pub fn invoice(
  store: runtime.Store(m),
  app: Ledger,
  account: String,
  id: String,
) -> Invoice {
  let assert Ok(rows) = runtime.inspect(store, app.invoices(account))
  let assert Ok(value) = list.key_find(rows, id)
  value
}

/// A collection outcome as the delivery recorded it, decoded with the
/// collection address's own codecs.
pub fn collected(
  outcome: folio.Outcome(String, String),
) -> folio.Outcome(Stage, Refusal) {
  case outcome {
    folio.Accepted(text) -> {
      let assert Ok(stage) = wire.stage().decode(text)
      folio.Accepted(stage)
    }
    folio.Refused(text) -> {
      let assert Ok(reason) = wire.refusal().decode(text)
      folio.Refused(reason)
    }
    folio.Owed -> folio.Owed
    folio.ReferenceViolation(table) -> folio.ReferenceViolation(table)
    folio.InvariantViolation(name) -> folio.InvariantViolation(name)
  }
}

/// Deliver every due item, all of them collection deadlines, and return
/// what each recorded.
fn deliver_all(
  store: runtime.Store(m),
) -> #(runtime.Store(m), List(folio.Outcome(Stage, Refusal))) {
  let assert Ok(tickets) = runtime.ready(store, 100)
  let #(store, outcomes) =
    list.fold(tickets, #(store, []), fn(acc, ticket) {
      let assert Ok(#(s, folio.Delivered("collection", outcome))) =
        runtime.deliver(acc.0, ticket)
      #(s, [collected(outcome), ..acc.1])
    })
  #(store, list.reverse(outcomes))
}

/// How the scenario reaches its deadlines. Memory steps its clock through
/// each one. PostgreSQL stamps turns with the database clock, so it waits
/// until every deadline has passed and delivers them as they fall due.
pub type Clock(m) {
  Stepped(at: fn(runtime.Store(m), Int) -> runtime.Store(m))
  Waited(until: fn(runtime.Store(m), Int) -> runtime.Store(m))
}

pub fn memory() -> Clock(folio.Memory) {
  Stepped(fn(store, now) {
    let assert Ok(store) = runtime.at(store, now)
    store
  })
}

pub fn database() -> Clock(folio.Postgres) {
  Waited(fn(store, until) { wait(store, until, until + 5000) })
}

// Poll the database clock in short steps, up to five seconds past `until`.
fn wait(
  store: runtime.Store(m),
  until: Int,
  deadline: Int,
) -> runtime.Store(m) {
  let assert Ok(now) = runtime.now(store)
  case now >= until, now > deadline {
    True, _ -> store
    _, True -> panic as "the database clock did not reach the deadline"
    _, _ -> {
      process.sleep(int.clamp(until - now, 1, 50))
      wait(store, until, deadline)
    }
  }
}

/// The scenario's invoices fall due at `base` plus 100, 200 and 300, so a
/// PostgreSQL run picks a base ahead of the database clock.
pub fn run(
  start: runtime.Store(m),
  app: Ledger,
  base: Int,
  clock: Clock(m),
) -> runtime.Store(m) {
  let s = case clock {
    Stepped(at) -> at(start, base)
    Waited(_) -> start
  }
  let assert Ok(#(s, folio.Accepted(1000))) =
    runtime.submit(s, "open-acme", app.credit, OpenAccount("acme", 1000))
  let assert Ok(#(s, folio.Refused(AccountExists))) =
    runtime.submit(s, "open-again", app.credit, OpenAccount("acme", 5))
  let assert Ok(#(s, folio.Accepted(IssuedWithin(600)))) =
    runtime.submit(
      s,
      "inv-1",
      app.invoice,
      wire.Issue("acme", "1", 400, base + 100),
    )
  let assert Ok(#(s, folio.Accepted(IssuedWithin(100)))) =
    runtime.submit(
      s,
      "inv-2",
      app.invoice,
      wire.Issue("acme", "2", 500, base + 200),
    )
  // The shared rule refuses an issue and a limit change alike.
  let assert Ok(#(s, folio.Refused(OverLimit(900, 1000)))) =
    runtime.submit(
      s,
      "inv-3",
      app.invoice,
      wire.Issue("acme", "3", 200, base + 300),
    )
  let assert Ok(#(s, folio.Refused(OverLimit(900, 800)))) =
    runtime.submit(s, "lower", app.credit, SetLimit("acme", 800))
  let assert Ok(#(s, folio.Refused(UnknownAccount))) =
    runtime.submit(s, "ghost", app.invoice, wire.Issue("ghost", "1", 10, 10))
  // Partial payment, then an over-payment that becomes account credit.
  let assert Ok(#(s, folio.Accepted(Receipt(150, 0, False)))) =
    runtime.submit(s, "p-1", app.payment, Pay("acme", "1", "p-1", 150))
  let assert Ok(#(s, folio.Refused(PartiallyPaid))) =
    runtime.submit(s, "cancel-1", app.invoice, Cancel("acme", "1"))
  let assert Ok(#(s, folio.Accepted(Receipt(250, 50, True)))) =
    runtime.submit(s, "p-2", app.payment, Pay("acme", "1", "p-2", 300))
  let assert Ok(#(s, folio.Refused(NotOpen))) =
    runtime.submit(s, "p-3", app.payment, Pay("acme", "1", "p-3", 10))
  let assert Ok(#(s, folio.Refused(DuplicatePayment))) =
    runtime.submit(s, "p-2-again", app.payment, Pay("acme", "2", "p-2", 10))
  let assert Ok(Some(Account(1000, 50))) =
    runtime.inspect(s, app.account("acme"))
  // Payment freed room under the limit for the third invoice.
  let assert Ok(#(s, folio.Accepted(IssuedWithin(300)))) =
    runtime.submit(
      s,
      "inv-3b",
      app.invoice,
      wire.Issue("acme", "3", 200, base + 300),
    )
  let assert Ok(#(s, folio.Accepted(Released(200)))) =
    runtime.submit(s, "cancel-3", app.invoice, Cancel("acme", "3"))
  let assert Ok(#(s, folio.Accepted(0))) =
    runtime.submit(s, "lower-ok", app.credit, SetLimit("acme", 500))
  // The deadline target is an ordinary address: an early call is refused.
  let assert Ok(#(s, folio.Refused(OutOfStep))) =
    runtime.submit(s, "early", app.collection, Collect("acme", "2", Remind))
  let assert #(500, 500) = within_limit(s, app, "acme")

  // Deadlines: invoice 1 is paid, 2 escalates, 3 was cancelled (disarmed).
  let assert Ok([]) = runtime.ready(s, 100)
  let s = case clock {
    Stepped(at) -> {
      let assert Ok([]) = runtime.ready(at(s, base + 99), 100)
      let assert #(s, [folio.Refused(Settled)]) = deliver_all(at(s, base + 100))
      let assert #(s, [folio.Accepted(Reminded)]) =
        deliver_all(at(s, base + 200))
      let assert #(s, []) = deliver_all(at(s, base + 300))
      let assert #(s, [folio.Accepted(Overdue)]) =
        deliver_all(at(s, base + 200 + ledger.grace))
      s
    }
    // Once every deadline has passed: the paid invoice's settles and the
    // open one's reminds, which arms an overdue step that is due already.
    Waited(until) -> {
      let s = until(s, base + 200 + ledger.grace)
      let assert #(s, [folio.Refused(Settled), folio.Accepted(Reminded)]) =
        deliver_all(s)
      let assert #(s, [folio.Accepted(Overdue)]) = deliver_all(s)
      s
    }
  }
  let assert Ok([]) = runtime.ready(s, 100)

  // Recorded decisions reproduce under the current rules.
  list.each(["inv-1", "inv-3", "lower", "p-2", "cancel-3"], fn(id) {
    let assert Ok(folio.Reproduced) = folio.replay(s, id)
    Nil
  })
  let assert Ok(None) = runtime.inspect(s, app.account("ghost"))
  s
}
