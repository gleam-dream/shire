//// The receivables domain and its one shared business rule: an account's
//// open total never exceeds its credit limit. Pure; no Shire types.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option}

/// The largest number that a `bigint` column holds. Memory has no columns, so
/// the rules bound what they accept, and both stores refuse the same commands.
pub const most = 9_223_372_036_854_775_807

pub type Account {
  Account(limit: Int, credit: Int)
}

pub type Status {
  Open
  Paid
  Cancelled
}

/// Collection progress of an open invoice.
pub type Stage {
  Current
  Reminded
  Overdue
}

pub type Invoice {
  Invoice(amount: Int, paid: Int, due: Int, status: Status, stage: Stage)
}

pub type Payment {
  Payment(invoice: String, amount: Int, applied: Int)
}

/// An account with all its invoices and payments, by ID.
pub type Book {
  Book(
    account: Account,
    invoices: Dict(String, Invoice),
    payments: Dict(String, Payment),
  )
}

/// What a decision that can raise the open total, or lower the limit, must
/// know: the account and what it owes now.
pub type Standing {
  Standing(account: Option(Account), open: Int)
}

/// Every business refusal of the ledger, shared by all workflows.
pub type Refusal {
  UnknownAccount
  AccountExists
  /// Below zero, or past what a column holds.
  InvalidLimit
  /// The open total that already exists and the limit it would breach.
  OverLimit(open: Int, limit: Int)
  InvoiceExists
  UnknownInvoice
  /// An amount that is not positive, or a number that a column would not hold:
  /// the amount, the due time, or the credit that a payment would leave.
  InvalidAmount
  NotOpen
  PartiallyPaid
  DuplicatePayment
  /// A collection step for an invoice that is no longer open.
  Settled
  /// A collection step that no longer matches the invoice's stage.
  OutOfStep
  /// Only a cancelled invoice can be reopened.
  NotCancelled
}

/// What is still owed on one invoice.
pub fn outstanding(invoice: Invoice) -> Int {
  case invoice.status {
    Open -> invoice.amount - invoice.paid
    Paid | Cancelled -> 0
  }
}

/// The account's open (unpaid) total over all of its invoices.
pub fn open_total(book: Book) -> Int {
  dict.values(book.invoices) |> list.map(outstanding) |> int.sum
}

/// The shared rule. Adding `extra` to the open total must stay within
/// `limit`. Returns the headroom that remains, or the refusal.
pub fn admit(limit: Int, open: Int, extra: Int) -> Result(Int, Refusal) {
  case open + extra <= limit {
    True -> Ok(limit - open - extra)
    False -> Error(OverLimit(open, limit))
  }
}

/// A payment applies up to the outstanding amount; the rest is credit.
pub fn split_payment(invoice: Invoice, amount: Int) -> #(Int, Int) {
  let applied = int.min(amount, outstanding(invoice))
  #(applied, amount - applied)
}
