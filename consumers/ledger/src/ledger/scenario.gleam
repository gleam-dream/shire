//// One deterministic business scenario, run unchanged on the memory
//// reference store and on PostgreSQL.

import folio/codec.{type Codec}
import folio/port
import folio/runtime
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import ledger.{type Ledger}
import ledger/policy.{
  type Book, type Invoice, type Refusal, type Stage, Account, AccountExists,
  Book, Cancelled, Current, DuplicatePayment, NotOpen, Open, OutOfStep,
  OverLimit, Overdue, Paid, PartiallyPaid, Payment, Reminded, Settled,
  UnknownAccount,
}
import ledger/wire.{
  Cancel, Collect, IssuedWithin, OpenAccount, Pay, Receipt, Released, Remind,
  SetLimit,
}

/// An account's book as a store's backend holds it, outside any turn.
pub type Reader(m) =
  fn(runtime.Store(m), String) -> Option(Book)

/// The account's open total and its limit, which it is within.
pub fn within_limit(book: Option(Book)) -> #(Int, Int) {
  let assert Some(book) = book
  let open = policy.open_total(book)
  let limit = book.account.limit
  let assert True = open <= limit
    as { "open " <> int.to_string(open) <> " > limit " <> int.to_string(limit) }
  #(open, limit)
}

pub fn invoice(book: Option(Book), id: String) -> Invoice {
  let assert Some(book) = book
  let assert Ok(value) = dict.get(book.invoices, id)
  value
}

/// The persisted status and collection stage of each of the scenario's
/// invoices, read back from the store. A delivery's reply says what the
/// decision answered; this says what the turn saved.
fn stages(book: Option(Book)) -> List(#(policy.Status, Stage)) {
  list.map(["1", "2", "3"], fn(id) {
    let value = invoice(book, id)
    #(value.status, value.stage)
  })
}

/// A recorded outcome, decoded with its address's own codecs.
pub fn decoded(
  outcome: runtime.Outcome(String, String),
  answer: Codec(a),
  refusal: Codec(r),
) -> runtime.Outcome(a, r) {
  case outcome {
    runtime.Accepted(text) -> {
      let assert Ok(value) = codec.decode(answer, text)
      runtime.Accepted(value)
    }
    runtime.Refused(text) -> {
      let assert Ok(reason) = codec.decode(refusal, text)
      runtime.Refused(reason)
    }
    other -> panic as { "no ledger rule answers " <> string.inspect(other) }
  }
}

pub fn collected(
  outcome: runtime.Outcome(String, String),
) -> runtime.Outcome(Stage, Refusal) {
  decoded(outcome, wire.stage(), wire.refusal())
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

pub fn memory() -> Clock(port.Memory(db)) {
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
/// PostgreSQL run picks a base ahead of the database clock. The store is
/// checked: each save must load again as the evolved state.
pub fn run(
  start: runtime.Store(m),
  app: Ledger(mode),
  book: Reader(m),
  base: Int,
  clock: Clock(m),
) -> runtime.Store(m) {
  let start = runtime.checked(start)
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
  let assert Some(Book(account: Account(1000, 50), payments:, ..)) =
    book(s, "acme")
  let assert True =
    payments
    == dict.from_list([
      #("p-1", Payment("1", 150, 150)),
      #("p-2", Payment("1", 300, 250)),
    ])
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
  let assert #(500, 500) = within_limit(book(s, "acme"))

  // Deadlines: invoice 1 is paid, 2 escalates, 3 was cancelled (disarmed).
  // After every stage, both what the delivery answered and what it saved.
  let assert Ok([]) = runtime.ready(s, 100)
  let assert [#(Paid, Current), #(Open, Current), #(Cancelled, Current)] =
    stages(book(s, "acme"))
  let s = case clock {
    Stepped(at) -> {
      let assert Ok([]) = runtime.ready(at(s, base + 99), 100)
      let assert #(s, [runtime.Refused(Settled)]) =
        deliver_all(at(s, base + 100))
      let assert [#(Paid, Current), #(Open, Current), #(Cancelled, Current)] =
        stages(book(s, "acme"))
      let assert #(s, [runtime.Accepted(Reminded)]) =
        deliver_all(at(s, base + 200))
      let assert [#(Paid, Current), #(Open, Reminded), #(Cancelled, Current)] =
        stages(book(s, "acme"))
      let assert #(s, []) = deliver_all(at(s, base + 300))
      let assert [#(Paid, Current), #(Open, Reminded), #(Cancelled, Current)] =
        stages(book(s, "acme"))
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
        stages(book(s, "acme"))
      let assert #(s, [runtime.Accepted(Overdue)]) = deliver_all(s)
      s
    }
  }
  let assert [#(Paid, Current), #(Open, Overdue), #(Cancelled, Current)] =
    stages(book(s, "acme"))
  let assert Ok([]) = runtime.ready(s, 100)

  // Recorded decisions reproduce under the current rules.
  list.each(["inv-1", "inv-3", "lower", "p-2", "cancel-3"], fn(id) {
    let assert Ok(runtime.Reproduced) = runtime.replay(s, id)
    Nil
  })
  let assert None = book(s, "ghost")
  s
}

/// A reopened invoice is collected like any other. Run it after `run`, from
/// the same base: every deadline here has passed by then, so none is waited
/// for and each is ready as soon as it is armed.
pub fn reopened(
  start: runtime.Store(m),
  app: Ledger(mode),
  book: Reader(m),
  base: Int,
) -> runtime.Store(m) {
  let s = runtime.checked(start)
  let due = base + 100
  let issue = fn(s, id) {
    let command = wire.Issue("back", id, 100, due)
    let assert Ok(#(s, runtime.Accepted(IssuedWithin(_)))) =
      runtime.submit(s, "back-" <> id, app.invoice, command)
    s
  }
  let cancel = fn(s, message, id) {
    let assert Ok(#(s, runtime.Accepted(Released(100)))) =
      runtime.submit(s, message, app.invoice, Cancel("back", id))
    s
  }
  let reopen = fn(s, message, id) {
    let assert Ok(#(s, runtime.Accepted(100))) =
      runtime.submit(s, message, app.reopen, wire.Reopen("back", id))
    s
  }
  let stands = fn(s, id) {
    let value = invoice(book(s, "back"), id)
    #(value.status, value.stage)
  }
  let assert Ok(#(s, runtime.Accepted(300))) =
    runtime.submit(s, "back-open", app.credit, OpenAccount("back", 300))

  // Cancelled and reopened: reminded at its due date, then overdue.
  let s = issue(s, "a") |> cancel("back-a-cancel", "a")
  let assert Ok([]) = runtime.ready(s, 100)
  let s = reopen(s, "back-a-reopen", "a")
  let #(s, outcome) = deliver_one(s, due)
  let assert runtime.Accepted(Reminded) = outcome
  let #(s, outcome) = deliver_one(s, due + ledger.grace)
  let assert runtime.Accepted(Overdue) = outcome
  let assert #(Open, Overdue) = stands(s, "a")
  // Reopened once overdue, it has no step left.
  let s = cancel(s, "back-a-cancel-2", "a") |> reopen("back-a-reopen-2", "a")
  let assert Ok([]) = runtime.ready(s, 100)

  // Cancelled again: the reopen's deadline outlives that and changes nothing.
  let s =
    issue(s, "b")
    |> cancel("back-b-cancel", "b")
    |> reopen("back-b-reopen", "b")
    |> cancel("back-b-cancel-2", "b")
  let #(s, outcome) = deliver_one(s, due)
  let assert runtime.Refused(Settled) = outcome
  let assert #(Cancelled, Current) = stands(s, "b")

  // Cancelled once reminded, it goes on from there: straight to overdue.
  let #(s, outcome) = issue(s, "c") |> deliver_one(due)
  let assert runtime.Accepted(Reminded) = outcome
  let s = cancel(s, "back-c-cancel", "c")
  let #(s, outcome) = deliver_one(s, due + ledger.grace)
  let assert runtime.Refused(Settled) = outcome
  let s = reopen(s, "back-c-reopen", "c")
  let #(s, outcome) = deliver_one(s, due + ledger.grace)
  let assert runtime.Accepted(Overdue) = outcome
  let assert #(Open, Overdue) = stands(s, "c")

  // Reopened before the deadline of `collection` fires, it has two for one
  // step: the first takes it.
  let #(s, outcome) = issue(s, "d") |> deliver_one(due)
  let assert runtime.Accepted(Reminded) = outcome
  let s = cancel(s, "back-d-cancel", "d") |> reopen("back-d-reopen", "d")
  let assert #(s, [runtime.Accepted(Overdue), runtime.Refused(OutOfStep)]) =
    deliver_all(s)
  let assert #(Open, Overdue) = stands(s, "d")
  let assert Ok([]) = runtime.ready(s, 100)
  list.each(reopens, fn(id) {
    let assert Ok(runtime.Reproduced) = runtime.replay(s, id)
    Nil
  })
  s
}

/// The message IDs of `reopened`'s reopens.
pub const reopens = [
  "back-a-reopen", "back-a-reopen-2", "back-b-reopen", "back-c-reopen",
  "back-d-reopen",
]

/// Deliver the only due item, a collection deadline set for `due`.
fn deliver_one(
  store: runtime.Store(m),
  due: Int,
) -> #(runtime.Store(m), runtime.Outcome(Stage, Refusal)) {
  let assert Ok([ticket]) = runtime.ready(store, 100)
  let assert True = runtime.due(ticket) == due
  let assert Ok(#(store, runtime.Recorded("collection", outcome))) =
    runtime.deliver(store, ticket)
  #(store, collected(outcome))
}
