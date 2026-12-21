//// Durable formats: one codec per command, answer and refusal type, and
//// the named columns of each record table. Everything here is hand-written
//// translation between application types and Folio's string codecs.

import folio/codec.{type Codec}
import folio/columns.{type Fields}
import gleam/result
import ledger/policy.{
  type Account, type Invoice, type Refusal, type Stage, type Status, Account,
  AccountExists, Cancelled, Current, DuplicatePayment, InvalidAmount,
  InvalidLimit, Invoice, InvoiceExists, NotOpen, Open, OutOfStep, OverLimit,
  Overdue, Paid, PartiallyPaid, Reminded, Settled, UnknownAccount,
  UnknownInvoice,
}

pub type CreditCommand {
  OpenAccount(account: String, limit: Int)
  SetLimit(account: String, limit: Int)
}

pub type InvoiceCommand {
  Issue(account: String, invoice: String, amount: Int, due: Int)
  Cancel(account: String, invoice: String)
}

pub type InvoiceAnswer {
  /// Headroom left under the limit after issuing.
  IssuedWithin(headroom: Int)
  /// The amount a cancellation released from the open total.
  Released(amount: Int)
}

pub type Pay {
  Pay(account: String, invoice: String, payment: String, amount: Int)
}

pub type Receipt {
  Receipt(applied: Int, credited: Int, settled: Bool)
}

pub type Step {
  Remind
  MarkOverdue
}

pub type Collect {
  Collect(account: String, invoice: String, step: Step)
}

/// Derive a codec with its own durable format name from a base codec.
fn via(
  base: Codec(b),
  format: String,
  into: fn(a) -> b,
  from: fn(b) -> Result(a, Nil),
) -> Codec(a) {
  codec.Codec(format, fn(a) { base.encode(into(a)) }, fn(s) {
    result.try(base.decode(s), from)
  })
}

pub fn credit_command() -> Codec(CreditCommand) {
  via(
    codec.pair(codec.text, codec.pair(codec.text, codec.integer)),
    "ledger.credit.v1",
    fn(c) {
      case c {
        OpenAccount(a, limit) -> #("open", #(a, limit))
        SetLimit(a, limit) -> #("limit", #(a, limit))
      }
    },
    fn(p) {
      case p {
        #("open", #(a, limit)) -> Ok(OpenAccount(a, limit))
        #("limit", #(a, limit)) -> Ok(SetLimit(a, limit))
        _ -> Error(Nil)
      }
    },
  )
}

pub fn invoice_command() -> Codec(InvoiceCommand) {
  via(
    codec.pair(
      codec.text,
      codec.pair(
        codec.text,
        codec.pair(codec.text, codec.pair(codec.integer, codec.integer)),
      ),
    ),
    "ledger.invoice.v1",
    fn(c) {
      case c {
        Issue(a, i, amount, due) -> #("issue", #(a, #(i, #(amount, due))))
        Cancel(a, i) -> #("cancel", #(a, #(i, #(0, 0))))
      }
    },
    fn(p) {
      case p {
        #("issue", #(a, #(i, #(amount, due)))) -> Ok(Issue(a, i, amount, due))
        #("cancel", #(a, #(i, #(0, 0)))) -> Ok(Cancel(a, i))
        _ -> Error(Nil)
      }
    },
  )
}

pub fn invoice_answer() -> Codec(InvoiceAnswer) {
  via(
    codec.pair(codec.text, codec.integer),
    "ledger.invoice-answer.v1",
    fn(a) {
      case a {
        IssuedWithin(n) -> #("issued", n)
        Released(n) -> #("released", n)
      }
    },
    fn(p) {
      case p {
        #("issued", n) -> Ok(IssuedWithin(n))
        #("released", n) -> Ok(Released(n))
        _ -> Error(Nil)
      }
    },
  )
}

pub fn pay() -> Codec(Pay) {
  via(
    codec.pair(
      codec.text,
      codec.pair(codec.text, codec.pair(codec.text, codec.integer)),
    ),
    "ledger.pay.v1",
    fn(p: Pay) { #(p.account, #(p.invoice, #(p.payment, p.amount))) },
    fn(t) {
      let #(a, #(i, #(p, n))) = t
      Ok(Pay(a, i, p, n))
    },
  )
}

pub fn receipt() -> Codec(Receipt) {
  via(
    codec.pair(codec.integer, codec.pair(codec.integer, codec.boolean)),
    "ledger.receipt.v1",
    fn(r: Receipt) { #(r.applied, #(r.credited, r.settled)) },
    fn(t) { Ok(Receipt(t.0, t.1.0, t.1.1)) },
  )
}

pub fn step_name(step: Step) -> String {
  case step {
    Remind -> "remind"
    MarkOverdue -> "overdue"
  }
}

fn parse_step(s: String) -> Result(Step, Nil) {
  case s {
    "remind" -> Ok(Remind)
    "overdue" -> Ok(MarkOverdue)
    _ -> Error(Nil)
  }
}

pub fn collect() -> Codec(Collect) {
  via(
    codec.pair(codec.text, codec.pair(codec.text, codec.text)),
    "ledger.collect.v1",
    fn(c: Collect) { #(c.account, #(c.invoice, step_name(c.step))) },
    fn(t) {
      use step <- result.map(parse_step(t.1.1))
      Collect(t.0, t.1.0, step)
    },
  )
}

pub fn stage_name(stage: Stage) -> String {
  case stage {
    Current -> "current"
    Reminded -> "reminded"
    Overdue -> "overdue"
  }
}

fn parse_stage(s: String) -> Result(Stage, Nil) {
  case s {
    "current" -> Ok(Current)
    "reminded" -> Ok(Reminded)
    "overdue" -> Ok(Overdue)
    _ -> Error(Nil)
  }
}

pub fn stage() -> Codec(Stage) {
  via(codec.text, "ledger.stage.v1", stage_name, parse_stage)
}

fn status_name(status: Status) -> String {
  case status {
    Open -> "open"
    Paid -> "paid"
    Cancelled -> "cancelled"
  }
}

fn parse_status(s: String) -> Result(Status, Nil) {
  case s {
    "open" -> Ok(Open)
    "paid" -> Ok(Paid)
    "cancelled" -> Ok(Cancelled)
    _ -> Error(Nil)
  }
}

pub fn refusal() -> Codec(Refusal) {
  via(
    codec.pair(codec.text, codec.pair(codec.integer, codec.integer)),
    "ledger.refusal.v1",
    fn(r) {
      case r {
        OverLimit(open, limit) -> #("over_limit", #(open, limit))
        UnknownAccount -> #("unknown_account", #(0, 0))
        AccountExists -> #("account_exists", #(0, 0))
        InvalidLimit -> #("invalid_limit", #(0, 0))
        InvoiceExists -> #("invoice_exists", #(0, 0))
        UnknownInvoice -> #("unknown_invoice", #(0, 0))
        InvalidAmount -> #("invalid_amount", #(0, 0))
        NotOpen -> #("not_open", #(0, 0))
        PartiallyPaid -> #("partially_paid", #(0, 0))
        DuplicatePayment -> #("duplicate_payment", #(0, 0))
        Settled -> #("settled", #(0, 0))
        OutOfStep -> #("out_of_step", #(0, 0))
      }
    },
    fn(p) {
      case p {
        #("over_limit", #(open, limit)) -> Ok(OverLimit(open, limit))
        #("unknown_account", #(0, 0)) -> Ok(UnknownAccount)
        #("account_exists", #(0, 0)) -> Ok(AccountExists)
        #("invalid_limit", #(0, 0)) -> Ok(InvalidLimit)
        #("invoice_exists", #(0, 0)) -> Ok(InvoiceExists)
        #("unknown_invoice", #(0, 0)) -> Ok(UnknownInvoice)
        #("invalid_amount", #(0, 0)) -> Ok(InvalidAmount)
        #("not_open", #(0, 0)) -> Ok(NotOpen)
        #("partially_paid", #(0, 0)) -> Ok(PartiallyPaid)
        #("duplicate_payment", #(0, 0)) -> Ok(DuplicatePayment)
        #("settled", #(0, 0)) -> Ok(Settled)
        #("out_of_step", #(0, 0)) -> Ok(OutOfStep)
        _ -> Error(Nil)
      }
    },
  )
}

pub fn account_fields() -> Fields(Account) {
  columns.pair(columns.integer("limit_cents"), columns.integer("credit_cents"))
  |> columns.map(fn(p) { Ok(Account(p.0, p.1)) }, fn(a: Account) {
    #(a.limit, a.credit)
  })
}

pub fn invoice_fields() -> Fields(Invoice) {
  columns.pair(
    columns.pair(columns.integer("amount_cents"), columns.integer("paid_cents")),
    columns.pair(
      columns.integer("due_at"),
      columns.pair(columns.text("status"), columns.text("stage")),
    ),
  )
  |> columns.map(
    fn(p) {
      let #(#(amount, paid), #(due, #(status, stage))) = p
      use status <- result.try(parse_status(status))
      use stage <- result.map(parse_stage(stage))
      Invoice(amount, paid, due, status, stage)
    },
    fn(i: Invoice) {
      #(
        #(i.amount, i.paid),
        #(i.due, #(status_name(i.status), stage_name(i.stage))),
      )
    },
  )
}

/// One recorded payment. The invoice is a plain field: a payment cannot be
/// declared as a child of an invoice, which is itself a child table.
pub type Payment {
  Payment(invoice: String, amount: Int, applied: Int)
}

pub fn payment_fields() -> Fields(Payment) {
  columns.pair(
    columns.text("invoice_id"),
    columns.pair(
      columns.integer("amount_cents"),
      columns.integer("applied_cents"),
    ),
  )
  |> columns.map(fn(p) { Ok(Payment(p.0, p.1.0, p.1.1)) }, fn(p: Payment) {
    #(p.invoice, #(p.amount, p.applied))
  })
}
