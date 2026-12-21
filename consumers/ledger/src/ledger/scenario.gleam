//// One deterministic business scenario, run unchanged on the memory
//// reference store and on PostgreSQL.

import folio/codec
import folio/port
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import ledger.{type Ledger}
import ledger/policy.{
  type Invoice, type Refusal, type Stage, Account, AccountExists, Cancelled,
  Current, DuplicatePayment, NotOpen, Open, OutOfStep, OverLimit, Overdue, Paid,
  PartiallyPaid, Reminded, Settled, UnknownAccount,
}
import ledger/wire.{
  Cancel, Collect, IssuedWithin, OpenAccount, Pay, Receipt, Released, Remind,
  SetLimit,
}

/// Every account's open total is within its limit.
pub fn within_limit(
  store: runtime.Store(m),
  app: Ledger(mode),
  account: String,
) {
  let assert Ok(Some(Account(limit, _))) =
    runtime.inspect(store, app.account(account))
  let open = open_total(store, app, account)
  let assert True = open <= limit
    as { account <> " open " <> int.to_string(open) <> " > limit" }
  #(open, limit)
}

pub fn open_total(
  store: runtime.Store(m),
  app: Ledger(mode),
  account: String,
) -> Int {
  let assert Ok(rows) = runtime.inspect(store, app.invoices(account))
  policy.open_total(list.map(rows, fn(row) { row.1 }))
}

pub fn invoice(
  store: runtime.Store(m),
  app: Ledger(mode),
  account: String,
  id: String,
) -> Invoice {
  let assert Ok(rows) = runtime.inspect(store, app.invoices(account))
  let assert Ok(value) = list.key_find(rows, id)
  value
}

/// The persisted status and collection stage of each of the scenario's
/// invoices, read back from the store. A delivery's reply says what the
/// decision answered; this says what the turn saved.
fn stages(
  store: runtime.Store(m),
  app: Ledger(mode),
) -> List(#(policy.Status, Stage)) {
  list.map(["1", "2", "3"], fn(id) {
    let value = invoice(store, app, "acme", id)
    #(value.status, value.stage)
  })
}

/// A collection outcome as the delivery recorded it, decoded with the
/// collection address's own codecs.
pub fn collected(
  outcome: runtime.Outcome(String, String),
) -> runtime.Outcome(Stage, Refusal) {
  case outcome {
    runtime.Accepted(text) -> {
      let assert Ok(stage) = codec.decode(wire.stage(), text)
      runtime.Accepted(stage)
    }
    runtime.Refused(text) -> {
      let assert Ok(reason) = codec.decode(wire.refusal(), text)
      runtime.Refused(reason)
    }
    runtime.Owed -> runtime.Owed
    runtime.ReferenceViolation(table) -> runtime.ReferenceViolation(table)
    runtime.InvariantViolation(name) -> runtime.InvariantViolation(name)
  }
}

/// Deliver every due item, all of them collection deadlines, and return
/// what each recorded.
fn deliver_all(
  store: runtime.Store(m),
) -> #(runtime.Store(m), List(runtime.Outcome(Stage, Refusal))) {
  let assert Ok(tickets) = runtime.ready(store, 100)
  let #(store, outcomes) =
    list.fold(tickets, #(store, []), fn(acc, ticket) {
      let assert Ok(#(s, runtime.Recorded("collection", outcome))) =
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

pub fn memory() -> Clock(port.Memory(Nil)) {
  Stepped(fn(store, now) {
    let assert Ok(store) = runtime.at(store, now)
    store
  })
}

pub fn database() -> Clock(port.Postgres) {
  Waited(fn(store, until) {
    let assert Ok(now) = runtime.now(store)
    wait(store, until, monotonic_ms() + int.max(until - now, 0) + 5000)
  })
}

@external(erlang, "ledger_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

// Poll the database clock in short steps. The bound is on this VM's
// monotonic clock, five seconds past the expected wait, so a database clock
// that stalls or lags fails the scenario instead of waiting forever.
fn wait(
  store: runtime.Store(m),
  until: Int,
  deadline: Int,
) -> runtime.Store(m) {
  let assert Ok(now) = runtime.now(store)
  case now >= until, monotonic_ms() > deadline {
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
  app: Ledger(mode),
  base: Int,
  clock: Clock(m),
) -> runtime.Store(m) {
  let s = case clock {
    Stepped(at) -> at(start, base)
    Waited(_) -> start
  }
  let assert Ok(#(s, runtime.Accepted(1000))) =
    runtime.submit(s, "open-acme", app.credit, OpenAccount("acme", 1000))
  let assert Ok(#(s, runtime.Refused(AccountExists))) =
    runtime.submit(s, "open-again", app.credit, OpenAccount("acme", 5))
  let assert Ok(#(s, runtime.Accepted(IssuedWithin(600)))) =
    runtime.submit(
      s,
      "inv-1",
      app.invoice,
      wire.Issue("acme", "1", 400, base + 100),
    )
  let assert Ok(#(s, runtime.Accepted(IssuedWithin(100)))) =
    runtime.submit(
      s,
      "inv-2",
      app.invoice,
      wire.Issue("acme", "2", 500, base + 200),
    )
  // The shared rule refuses an issue and a limit change alike.
  let assert Ok(#(s, runtime.Refused(OverLimit(900, 1000)))) =
    runtime.submit(
      s,
      "inv-3",
      app.invoice,
      wire.Issue("acme", "3", 200, base + 300),
    )
  let assert Ok(#(s, runtime.Refused(OverLimit(900, 800)))) =
    runtime.submit(s, "lower", app.credit, SetLimit("acme", 800))
  let assert Ok(#(s, runtime.Refused(UnknownAccount))) =
    runtime.submit(s, "ghost", app.invoice, wire.Issue("ghost", "1", 10, 10))
  // Partial payment, then an over-payment that becomes account credit.
  let assert Ok(#(s, runtime.Accepted(Receipt(150, 0, False)))) =
    runtime.submit(s, "p-1", app.payment, Pay("acme", "1", "p-1", 150))
  let assert Ok(#(s, runtime.Refused(PartiallyPaid))) =
    runtime.submit(s, "cancel-1", app.invoice, Cancel("acme", "1"))
  let assert Ok(#(s, runtime.Accepted(Receipt(250, 50, True)))) =
    runtime.submit(s, "p-2", app.payment, Pay("acme", "1", "p-2", 300))
  let assert Ok(#(s, runtime.Refused(NotOpen))) =
    runtime.submit(s, "p-3", app.payment, Pay("acme", "1", "p-3", 10))
  let assert Ok(#(s, runtime.Refused(DuplicatePayment))) =
    runtime.submit(s, "p-2-again", app.payment, Pay("acme", "2", "p-2", 10))
  let assert Ok(Some(Account(1000, 50))) =
    runtime.inspect(s, app.account("acme"))
  // Payment freed room under the limit for the third invoice.
  let assert Ok(#(s, runtime.Accepted(IssuedWithin(300)))) =
    runtime.submit(
      s,
      "inv-3b",
      app.invoice,
      wire.Issue("acme", "3", 200, base + 300),
    )
  let assert Ok(#(s, runtime.Accepted(Released(200)))) =
    runtime.submit(s, "cancel-3", app.invoice, Cancel("acme", "3"))
  let assert Ok(#(s, runtime.Accepted(0))) =
    runtime.submit(s, "lower-ok", app.credit, SetLimit("acme", 500))
  // The deadline target is an ordinary address: an early call is refused.
  let assert Ok(#(s, runtime.Refused(OutOfStep))) =
    runtime.submit(s, "early", app.collection, Collect("acme", "2", Remind))
  let assert #(500, 500) = within_limit(s, app, "acme")

  // Deadlines: invoice 1 is paid, 2 escalates, 3 was cancelled (disarmed).
  // After every stage, both what the delivery answered and what it saved.
  let assert Ok([]) = runtime.ready(s, 100)
  let assert [#(Paid, Current), #(Open, Current), #(Cancelled, Current)] =
    stages(s, app)
  let s = case clock {
    Stepped(at) -> {
      let assert Ok([]) = runtime.ready(at(s, base + 99), 100)
      let assert #(s, [runtime.Refused(Settled)]) =
        deliver_all(at(s, base + 100))
      let assert [#(Paid, Current), #(Open, Current), #(Cancelled, Current)] =
        stages(s, app)
      let assert #(s, [runtime.Accepted(Reminded)]) =
        deliver_all(at(s, base + 200))
      let assert [#(Paid, Current), #(Open, Reminded), #(Cancelled, Current)] =
        stages(s, app)
      let assert #(s, []) = deliver_all(at(s, base + 300))
      let assert [#(Paid, Current), #(Open, Reminded), #(Cancelled, Current)] =
        stages(s, app)
      let assert #(s, [runtime.Accepted(Overdue)]) =
        deliver_all(at(s, base + 200 + ledger.grace))
      s
    }
    // Once every deadline has passed: the paid invoice's settles and the
    // open one's reminds, which arms an overdue step that is due already.
    Waited(until) -> {
      let s = until(s, base + 200 + ledger.grace)
      let assert #(s, [runtime.Refused(Settled), runtime.Accepted(Reminded)]) =
        deliver_all(s)
      let assert [#(Paid, Current), #(Open, Reminded), #(Cancelled, Current)] =
        stages(s, app)
      let assert #(s, [runtime.Accepted(Overdue)]) = deliver_all(s)
      s
    }
  }
  let assert [#(Paid, Current), #(Open, Overdue), #(Cancelled, Current)] =
    stages(s, app)
  let assert Ok([]) = runtime.ready(s, 100)

  // Recorded decisions reproduce under the current rules.
  list.each(["inv-1", "inv-3", "lower", "p-2", "cancel-3"], fn(id) {
    let assert Ok(runtime.Reproduced) = runtime.replay(s, id)
    Nil
  })
  let assert Ok(None) = runtime.inspect(s, app.account("ghost"))
  s
}
