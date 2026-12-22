//// Durable formats: one codec per command, answer and refusal type, each a
//// first version, and the codecs of the state and facts kept for replay.
//// Each case is declared once; the encoders are exhaustive and the decoders
//// are derived.

import folio/codec.{type Codec}
import ledger/policy.{
  type Account, type Invoice, type Refusal, type Stage, type Standing, Account,
  AccountExists, Cancelled, Current, DuplicatePayment, InvalidAmount,
  InvalidLimit, Invoice, InvoiceExists, NotCancelled, NotOpen, Open, OutOfStep,
  OverLimit, Overdue, Paid, PartiallyPaid, Reminded, Settled, Standing,
  UnknownAccount, UnknownInvoice,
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

/// Reopen a cancelled invoice.
pub type Reopen {
  Reopen(account: String, invoice: String)
}

/// Delete an account that owes nothing.
pub type Close {
  Close(account: String)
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

pub fn credit_command() -> Codec(CreditCommand) {
  let open =
    codec.variant("open", account_amount(), fn(p) { OpenAccount(p.0, p.1) })
  let limit =
    codec.variant("limit", account_amount(), fn(p) { SetLimit(p.0, p.1) })
  codec.variants([codec.case_of(open), codec.case_of(limit)], fn(c) {
    case c {
      OpenAccount(a, n) -> codec.tag(open, #(a, n))
      SetLimit(a, n) -> codec.tag(limit, #(a, n))
    }
  })
  |> codec.initial("ledger credit", _)
}

fn account_amount() -> Codec(#(String, Int)) {
  codec.pair(codec.text, codec.integer)
}

fn account_invoice() -> Codec(#(String, String)) {
  codec.pair(codec.text, codec.text)
}

pub fn invoice_command() -> Codec(InvoiceCommand) {
  let issue =
    codec.variant(
      "issue",
      codec.pair(account_invoice(), codec.pair(codec.integer, codec.integer)),
      fn(p) { Issue(p.0.0, p.0.1, p.1.0, p.1.1) },
    )
  let cancel =
    codec.variant("cancel", account_invoice(), fn(p) { Cancel(p.0, p.1) })
  codec.variants([codec.case_of(issue), codec.case_of(cancel)], fn(c) {
    case c {
      Issue(a, i, amount, due) -> codec.tag(issue, #(#(a, i), #(amount, due)))
      Cancel(a, i) -> codec.tag(cancel, #(a, i))
    }
  })
  |> codec.initial("ledger invoice", _)
}

pub fn invoice_answer() -> Codec(InvoiceAnswer) {
  let issued = codec.variant("issued", codec.integer, IssuedWithin)
  let released = codec.variant("released", codec.integer, Released)
  codec.variants([codec.case_of(issued), codec.case_of(released)], fn(a) {
    case a {
      IssuedWithin(n) -> codec.tag(issued, n)
      Released(n) -> codec.tag(released, n)
    }
  })
  |> codec.initial("ledger invoice answer", _)
}

pub fn reopen() -> Codec(Reopen) {
  let reopen =
    codec.variant("reopen", account_invoice(), fn(p) { Reopen(p.0, p.1) })
  codec.variants([codec.case_of(reopen)], fn(r: Reopen) {
    codec.tag(reopen, #(r.account, r.invoice))
  })
  |> codec.initial("ledger reopen", _)
}

pub fn close() -> Codec(Close) {
  codec.text
  |> codec.map("ledger.close", fn(c: Close) { c.account }, fn(a) {
    Ok(Close(a))
  })
  |> codec.initial("ledger close", _)
}

pub fn pay() -> Codec(Pay) {
  let pay =
    codec.variant("pay", codec.pair(account_invoice(), account_amount()), fn(p) {
      Pay(p.0.0, p.0.1, p.1.0, p.1.1)
    })
  codec.variants([codec.case_of(pay)], fn(p: Pay) {
    codec.tag(pay, #(#(p.account, p.invoice), #(p.payment, p.amount)))
  })
  |> codec.initial("ledger pay", _)
}

pub fn receipt() -> Codec(Receipt) {
  let receipt =
    codec.variant(
      "receipt",
      codec.pair(codec.integer, codec.pair(codec.integer, codec.boolean)),
      fn(p) { Receipt(p.0, p.1.0, p.1.1) },
    )
  codec.variants([codec.case_of(receipt)], fn(r: Receipt) {
    codec.tag(receipt, #(r.applied, #(r.credited, r.settled)))
  })
  |> codec.initial("ledger receipt", _)
}

pub fn collect() -> Codec(Collect) {
  let collect =
    codec.variant(
      "collect",
      codec.pair(
        account_invoice(),
        codec.enum([#("remind", Remind), #("overdue", MarkOverdue)]),
      ),
      fn(p) { Collect(p.0.0, p.0.1, p.1) },
    )
  codec.variants([codec.case_of(collect)], fn(c: Collect) {
    codec.tag(collect, #(#(c.account, c.invoice), c.step))
  })
  |> codec.initial("ledger collect", _)
}

pub fn stage() -> Codec(Stage) {
  codec.enum(stages)
  |> codec.initial("ledger stage", _)
}

/// The answer of `credit` and `reopen`: cents.
pub fn cents() -> Codec(Int) {
  codec.initial("ledger cents", codec.integer)
}

const stages = [
  #("current", Current),
  #("reminded", Reminded),
  #("overdue", Overdue),
]

const statuses = [#("open", Open), #("paid", Paid), #("cancelled", Cancelled)]

/// Every refusal but one carries no payload.
pub fn refusal() -> Codec(Refusal) {
  let over_limit =
    codec.variant("over_limit", codec.pair(codec.integer, codec.integer), fn(p) {
      OverLimit(p.0, p.1)
    })
  let unknown_account = codec.constant("unknown_account", UnknownAccount)
  let account_exists = codec.constant("account_exists", AccountExists)
  let invalid_limit = codec.constant("invalid_limit", InvalidLimit)
  let invoice_exists = codec.constant("invoice_exists", InvoiceExists)
  let unknown_invoice = codec.constant("unknown_invoice", UnknownInvoice)
  let invalid_amount = codec.constant("invalid_amount", InvalidAmount)
  let not_open = codec.constant("not_open", NotOpen)
  let partially_paid = codec.constant("partially_paid", PartiallyPaid)
  let duplicate = codec.constant("duplicate_payment", DuplicatePayment)
  let settled = codec.constant("settled", Settled)
  let out_of_step = codec.constant("out_of_step", OutOfStep)
  let not_cancelled = codec.constant("not_cancelled", NotCancelled)
  codec.variants(
    [
      codec.case_of(over_limit),
      codec.case_of(unknown_account),
      codec.case_of(account_exists),
      codec.case_of(invalid_limit),
      codec.case_of(invoice_exists),
      codec.case_of(unknown_invoice),
      codec.case_of(invalid_amount),
      codec.case_of(not_open),
      codec.case_of(partially_paid),
      codec.case_of(duplicate),
      codec.case_of(settled),
      codec.case_of(out_of_step),
      codec.case_of(not_cancelled),
    ],
    fn(r) {
      case r {
        OverLimit(open, limit) -> codec.tag(over_limit, #(open, limit))
        UnknownAccount -> codec.tag(unknown_account, Nil)
        AccountExists -> codec.tag(account_exists, Nil)
        InvalidLimit -> codec.tag(invalid_limit, Nil)
        InvoiceExists -> codec.tag(invoice_exists, Nil)
        UnknownInvoice -> codec.tag(unknown_invoice, Nil)
        InvalidAmount -> codec.tag(invalid_amount, Nil)
        NotOpen -> codec.tag(not_open, Nil)
        PartiallyPaid -> codec.tag(partially_paid, Nil)
        DuplicatePayment -> codec.tag(duplicate, Nil)
        Settled -> codec.tag(settled, Nil)
        OutOfStep -> codec.tag(out_of_step, Nil)
        NotCancelled -> codec.tag(not_cancelled, Nil)
      }
    },
  )
  |> codec.initial("ledger refusal", _)
}

/// The state and facts that receipts keep for replay.
pub fn account() -> Codec(Account) {
  codec.pair(codec.integer, codec.integer)
  |> codec.map("ledger.account", fn(a: Account) { #(a.limit, a.credit) }, fn(p) {
    Ok(Account(p.0, p.1))
  })
}

pub fn invoice() -> Codec(Invoice) {
  codec.pair(
    codec.pair(codec.integer, codec.integer),
    codec.pair(
      codec.integer,
      codec.pair(codec.enum(statuses), codec.enum(stages)),
    ),
  )
  |> codec.map(
    "ledger.invoice",
    fn(i: Invoice) { #(#(i.amount, i.paid), #(i.due, #(i.status, i.stage))) },
    fn(p) {
      let #(#(amount, paid), #(due, #(status, stage))) = p
      Ok(Invoice(amount, paid, due, status, stage))
    },
  )
}

pub fn standing() -> Codec(Standing) {
  codec.pair(codec.option(account()), codec.integer)
  |> codec.map(
    "ledger.standing",
    fn(s: Standing) { #(s.account, s.open) },
    fn(p) { Ok(Standing(p.0, p.1)) },
  )
}
