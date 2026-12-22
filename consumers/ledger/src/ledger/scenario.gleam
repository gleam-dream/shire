//// One list of commands for both stores of the ledger, which
//// `folio/conformance` compares, and what each command must come to.

import folio/codec
import folio/conformance.{type Step, call, deliver, only_postgres}
import folio/error
import folio/runtime
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import ledger.{type Ledger}
import ledger/policy.{
  type Book, type Invoice, type Refusal, type Stage, Account, Book, Cancelled,
  Current, Invoice, Open, Overdue, Paid, Payment,
}
import ledger/wire.{
  Cancel, Close, Collect, Issue, OpenAccount, Pay, Remind, Reopen, SetLimit,
}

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

/// A recorded outcome of `collection`, decoded with its address's codecs.
pub fn collected(
  outcome: runtime.Outcome(String, String),
) -> runtime.Outcome(Stage, Refusal) {
  case outcome {
    runtime.Accepted(text) -> {
      let assert Ok(value) = codec.decode(wire.stage(), text)
      runtime.Accepted(value)
    }
    runtime.Refused(text) -> {
      let assert Ok(reason) = codec.decode(wire.refusal(), text)
      runtime.Refused(reason)
    }
    other -> panic as { "no ledger rule answers " <> string.inspect(other) }
  }
}

/// The most that a `bigint` column holds.
const most = 9_223_372_036_854_775_807

/// PostgreSQL alone ends such a turn; memory has no columns.
fn unfit(step: Step) -> #(Step, String) {
  let fault = error.Port("a parameter does not fit int8")
  #(
    only_postgres(step, fails: fault),
    "failed " <> string.inspect(fault) <> " on PostgreSQL alone",
  )
}

/// The commands with what each comes to. The invoices of `acme` fall due just
/// after `base`, which has to be ahead of the database clock, so that every
/// command runs before the first delivery.
pub fn steps(app: Ledger(mode), base: Int) -> List(#(Step, String)) {
  let next = deliver(within: 5000)
  list.append(
    [
      #(call("open", app.credit, OpenAccount("acme", 1000)), "accepted 1000"),
      #(
        call("open-again", app.credit, OpenAccount("acme", 5)),
        "refused AccountExists",
      ),
      unfit(call("vast", app.credit, OpenAccount("vast", most + 1))),
      #(
        call("inv-1", app.invoice, Issue("acme", "1", 400, base + 100)),
        "accepted IssuedWithin(600)",
      ),
      // An account that owes nothing can be closed.
      #(
        call("close-1", app.closing, Close("acme")),
        "refused OverLimit(400, 0)",
      ),
      #(call("close-2", app.closing, Close("ghost")), "refused UnknownAccount"),
      #(call("brief", app.credit, OpenAccount("brief", 5)), "accepted 5"),
      #(call("close-3", app.closing, Close("brief")), "accepted Nil"),
      #(
        call("inv-2", app.invoice, Issue("acme", "2", 500, base + 200)),
        "accepted IssuedWithin(100)",
      ),
      // The shared rule refuses an issue and a limit change alike.
      #(
        call("inv-3", app.invoice, Issue("acme", "3", 200, base + 300)),
        "refused OverLimit(900, 1000)",
      ),
      #(
        call("lower", app.credit, SetLimit("acme", 800)),
        "refused OverLimit(900, 800)",
      ),
      #(
        call("ghost", app.invoice, Issue("ghost", "1", 10, 10)),
        "refused UnknownAccount",
      ),
      // Partial payment, then an over-payment that becomes account credit.
      #(
        call("p-1", app.payment, Pay("acme", "1", "p-1", 150)),
        "accepted Receipt(150, 0, False)",
      ),
      #(
        call("cancel-1", app.invoice, Cancel("acme", "1")),
        "refused PartiallyPaid",
      ),
      #(
        call("p-2", app.payment, Pay("acme", "1", "p-2", 300)),
        "accepted Receipt(250, 50, True)",
      ),
      #(
        call("p-3", app.payment, Pay("acme", "1", "p-3", 10)),
        "refused NotOpen",
      ),
      #(
        call("p-2-again", app.payment, Pay("acme", "2", "p-2", 10)),
        "refused DuplicatePayment",
      ),
      // Payment freed room under the limit for the third invoice.
      #(
        call("inv-3b", app.invoice, Issue("acme", "3", 200, base + 300)),
        "accepted IssuedWithin(300)",
      ),
      #(
        call("cancel-3", app.invoice, Cancel("acme", "3")),
        "accepted Released(200)",
      ),
      // The amount fits its column. With the credit there is, it does not.
      #(
        call("inv-4", app.invoice, Issue("acme", "4", 10, base + 400)),
        "accepted IssuedWithin(490)",
      ),
      unfit(call("p-4", app.payment, Pay("acme", "4", "p-4", most))),
      #(
        call("cancel-4", app.invoice, Cancel("acme", "4")),
        "accepted Released(10)",
      ),
      #(call("lower-ok", app.credit, SetLimit("acme", 500)), "accepted 0"),
      // The deadline target is an ordinary address: an early call is refused.
      #(
        call("early", app.collection, Collect("acme", "2", Remind)),
        "refused OutOfStep",
      ),
      // Invoice 1 is paid, 2 escalates, 3 and 4 were cancelled.
      #(next, "refused Settled"),
      #(next, "accepted Reminded"),
      #(next, "accepted Overdue"),
    ],
    reopened(app, base + 100, next),
  )
}

/// A reopened invoice is collected like any other. Every deadline here has
/// passed by then.
fn reopened(app: Ledger(mode), due: Int, next: Step) -> List(#(Step, String)) {
  let issue = fn(id) {
    call("back-" <> id, app.invoice, Issue("back", id, 100, due))
  }
  let cancel = fn(message, id) {
    #(call(message, app.invoice, Cancel("back", id)), "accepted Released(100)")
  }
  let reopen = fn(message, id) {
    #(call(message, app.reopen, Reopen("back", id)), "accepted 100")
  }
  [
    #(call("back", app.credit, OpenAccount("back", 300)), "accepted 300"),
    // Cancelled and reopened: reminded at its due date, then overdue.
    #(issue("a"), "accepted IssuedWithin(200)"),
    cancel("back-a-cancel", "a"),
    reopen("back-a-reopen", "a"),
    #(next, "accepted Reminded"),
    #(next, "accepted Overdue"),
    // Reopened once overdue, it has no step left.
    cancel("back-a-cancel-2", "a"),
    reopen("back-a-reopen-2", "a"),
    // Cancelled again: the reopen's deadline outlives that and changes nothing.
    #(issue("b"), "accepted IssuedWithin(100)"),
    cancel("back-b-cancel", "b"),
    reopen("back-b-reopen", "b"),
    cancel("back-b-cancel-2", "b"),
    #(next, "refused Settled"),
    // Cancelled once reminded, it goes on from there: straight to overdue.
    #(issue("c"), "accepted IssuedWithin(100)"),
    #(next, "accepted Reminded"),
    cancel("back-c-cancel", "c"),
    #(next, "refused Settled"),
    reopen("back-c-reopen", "c"),
    #(next, "accepted Overdue"),
    // Reopened before the deadline of `collection` fires, it has two for one
    // step: the first takes it.
    #(issue("d"), "accepted IssuedWithin(0)"),
    #(next, "accepted Reminded"),
    cancel("back-d-cancel", "d"),
    reopen("back-d-reopen", "d"),
    #(next, "accepted Overdue"),
    #(next, "refused OutOfStep"),
  ]
}

/// What the accounts that `steps` names hold after them. An account that is
/// not there has no book.
pub fn books(base: Int) -> List(#(String, Option(Book))) {
  let due = base + 100
  let back = fn(status, stage) { Invoice(100, 0, due, status, stage) }
  [
    #(
      "acme",
      Some(Book(
        account: Account(limit: 500, credit: 50),
        invoices: dict.from_list([
          #("1", Invoice(400, 400, due, Paid, Current)),
          #("2", Invoice(500, 0, base + 200, Open, Overdue)),
          #("3", Invoice(200, 0, base + 300, Cancelled, Current)),
          #("4", Invoice(10, 0, base + 400, Cancelled, Current)),
        ]),
        payments: dict.from_list([
          #("p-1", Payment("1", 150, 150)),
          #("p-2", Payment("1", 300, 250)),
        ]),
      )),
    ),
    #(
      "back",
      Some(Book(
        account: Account(limit: 300, credit: 0),
        invoices: dict.from_list([
          #("a", back(Open, Overdue)),
          #("b", back(Cancelled, Current)),
          #("c", back(Open, Overdue)),
          #("d", back(Open, Overdue)),
        ]),
        payments: dict.new(),
      )),
    ),
    #("ghost", None),
    #("vast", None),
  ]
}

/// Message IDs of recorded turns, one for each kind of decision and every
/// reopen.
pub const recorded = [
  "inv-1", "inv-3", "lower", "p-2", "cancel-3", "back-a-reopen",
  "back-a-reopen-2", "back-b-reopen", "back-c-reopen", "back-d-reopen",
]
