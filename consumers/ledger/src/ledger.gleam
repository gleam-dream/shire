//// One company's receivables as a Folio context rooted on the account id.
////
//// Five workflows write overlapping rows of three tables of the
//// application's own (`priv/migrations`):
////
//// - `credit` opens an account and changes its limit;
//// - `invoice` issues and cancels invoices and owns the due-date deadline;
//// - `payment` records payments, settles invoices and turns over-payment
////   into account credit;
//// - `collection` is the deadline target: reminder, then overdue;
//// - `reopen` reopens a cancelled invoice and arms a deadline of its own for
////   the next collection step.
////
//// The shared rule, `policy.admit`, spans all invoices of an account, and
//// no `CHECK` can state it. It holds because the three workflows that can
//// break it, `credit`, `invoice` and `reopen`, load the account's
//// `Standing` in their own turn and decide from it. PostgreSQL's
//// serializable transactions then refuse two turns that each fit but
//// together do not. A new workflow that raises the open total has to do the
//// same: nothing in the types, the engine or the schema makes it. The query
//// `ledger/sql/over_limit.sql` finds an account where one did not.
////
//// The rules are here, once. `ledger/memory` and `ledger/postgres` hold the
//// ports.

import folio/codec
import folio/context
import folio/port.{type Port}
import folio/workflow.{type Address}
import gleam/option.{type Option, None, Some}
import gleam/result
import ledger/policy.{
  type Account, type Invoice, type Payment, type Refusal, type Stage,
  type Standing, Account, Cancelled, Current, InvalidAmount, InvalidLimit,
  Invoice, InvoiceExists, NotCancelled, NotOpen, Open, OutOfStep, Overdue, Paid,
  PartiallyPaid, Payment, Reminded, Settled, Standing, UnknownAccount,
  UnknownInvoice,
}
import ledger/wire.{
  type Collect, type CreditCommand, type InvoiceAnswer, type InvoiceCommand,
  type Pay, type Receipt, type Reopen, Cancel, Collect, Issue, IssuedWithin,
  MarkOverdue, OpenAccount, Receipt, Released, Remind, SetLimit,
}

/// Ticks between the reminder and the overdue escalation.
pub const grace = 1000

pub type Ledger(mode) {
  Ledger(
    definition: context.Definition(mode),
    credit: Address(CreditCommand, Int, Refusal),
    invoice: Address(InvoiceCommand, InvoiceAnswer, Refusal),
    payment: Address(Pay, Receipt, Refusal),
    collection: Address(Collect, Stage, Refusal),
    reopen: Address(Reopen, Int, Refusal),
  )
}

/// One port per workflow, all for one backend. A port's type reads: backend,
/// command, state, facts, change.
pub type Ports(mode) {
  Ports(
    /// The fact is the open total.
    credit: Port(mode, CreditCommand, Option(Account), Int, Account),
    /// The fact is `None` for a cancellation, which only lowers the total.
    invoice: Port(
      mode,
      InvoiceCommand,
      Option(Invoice),
      Option(Standing),
      InvoiceChange,
    ),
    payment: Port(mode, Pay, Paying, Nil, Settlement),
    collection: Port(mode, Collect, Option(Invoice), Nil, Escalation),
    reopen: Port(mode, Reopen, Option(Invoice), Standing, Reopened),
  )
}

pub type InvoiceChange {
  Issued(value: Invoice, account: String, invoice: String)
  Withdrawn(value: Invoice)
}

pub type Paying {
  Paying(account: Option(Account), invoice: Option(Invoice), recorded: Bool)
}

pub type Settlement {
  Settlement(account: Account, invoice: Invoice, payment: Payment)
}

pub type Escalation {
  Escalation(account: String, invoice: String, value: Invoice)
}

pub type Reopened {
  Reopened(account: String, invoice: String, value: Invoice)
}

/// The ledger over one backend's ports. Every workflow keeps evidence for
/// replay.
pub fn new(ports: Ports(mode)) -> Result(Ledger(mode), context.Problem) {
  let ctx = context.rooted("ledger", codec.text) |> context.revision(1)
  let reason = wire.refusal()
  let #(ctx, credit) =
    workflow.at(
      ctx,
      "credit",
      key: fn(c: CreditCommand) { c.account },
      command: wire.credit_command(),
      answer: wire.cents(),
      refusal: reason,
    )
  let #(ctx, invoice) =
    workflow.under(
      ctx,
      "invoice",
      part: codec.text,
      key: fn(c: InvoiceCommand) { #(c.account, c.invoice) },
      command: wire.invoice_command(),
      answer: wire.invoice_answer(),
      refusal: reason,
    )
  let #(ctx, payment) =
    workflow.under(
      ctx,
      "payment",
      part: codec.text,
      key: fn(c: Pay) { #(c.account, c.invoice) },
      command: wire.pay(),
      answer: wire.receipt(),
      refusal: reason,
    )
  let #(ctx, collection) =
    workflow.under(
      ctx,
      "collection",
      part: codec.text,
      key: fn(c: Collect) { #(c.account, c.invoice) },
      command: wire.collect(),
      answer: wire.stage(),
      refusal: reason,
    )
  let #(ctx, reopen) =
    workflow.under(
      ctx,
      "reopen",
      part: codec.text,
      key: fn(c: Reopen) { #(c.account, c.invoice) },
      command: wire.reopen(),
      answer: wire.cents(),
      refusal: reason,
    )

  let one_invoice = codec.option(wire.invoice())
  let crediting =
    workflow.define(
      credit,
      ports.credit
        |> port.recorded(
          state: codec.option(wire.account()),
          facts: codec.integer,
        ),
      decide: decide_credit,
      evolve: fn(_, account) { Some(account) },
      react: fn(_, _, _) { [] },
    )
  let invoicing =
    workflow.define(
      invoice,
      ports.invoice
        |> port.recorded(
          state: one_invoice,
          facts: codec.option(wire.standing()),
        ),
      decide: decide_invoice,
      evolve: fn(_, change: InvoiceChange) { Some(change.value) },
      react: fn(_, change, _) {
        case change {
          Issued(value, account, id) -> [
            workflow.arm(
              collection,
              Collect(account, id, Remind),
              slot: "due",
              due: value.due,
            ),
          ]
          Withdrawn(_) -> [workflow.disarm("due")]
        }
      },
    )
  let paying =
    workflow.define(
      payment,
      ports.payment |> port.recorded(state: paying_state(), facts: codec.unit),
      decide: decide_payment,
      evolve: fn(_, s: Settlement) {
        Paying(Some(s.account), Some(s.invoice), True)
      },
      react: fn(_, _, _) { [] },
    )
  let collecting =
    workflow.define(
      collection,
      ports.collection |> port.recorded(state: one_invoice, facts: codec.unit),
      decide: decide_collection,
      evolve: fn(_, e: Escalation) { Some(e.value) },
      react: fn(_, e: Escalation, _) {
        case e.value.stage {
          Reminded -> [
            workflow.arm(
              collection,
              Collect(e.account, e.invoice, MarkOverdue),
              slot: "overdue",
              due: e.value.due + grace,
            ),
          ]
          Current | Overdue -> []
        }
      },
    )
  let reopening =
    workflow.define(
      reopen,
      ports.reopen
        |> port.recorded(state: one_invoice, facts: wire.standing()),
      decide: decide_reopen,
      evolve: fn(_, r: Reopened) { Some(r.value) },
      // The slot is this instance's own. A later cancellation cannot disarm
      // it, and `collection` then refuses the step.
      react: fn(_, r: Reopened, _) {
        case r.value.stage {
          Current -> [
            workflow.arm(
              collection,
              Collect(r.account, r.invoice, Remind),
              slot: "collect",
              due: r.value.due,
            ),
          ]
          Reminded -> [
            workflow.arm(
              collection,
              Collect(r.account, r.invoice, MarkOverdue),
              slot: "collect",
              due: r.value.due + grace,
            ),
          ]
          Overdue -> []
        }
      },
    )
  use definition <- result.map(
    ctx
    |> context.workflow(crediting)
    |> context.workflow(invoicing)
    |> context.workflow(paying)
    |> context.workflow(collecting)
    |> context.workflow(reopening)
    |> context.build,
  )
  Ledger(definition:, credit:, invoice:, payment:, collection:, reopen:)
}

fn paying_state() -> codec.Codec(Paying) {
  codec.pair(
    codec.option(wire.account()),
    codec.pair(codec.option(wire.invoice()), codec.boolean),
  )
  |> codec.map(
    "ledger.paying",
    fn(p: Paying) { #(p.account, #(p.invoice, p.recorded)) },
    fn(p) { Ok(Paying(p.0, p.1.0, p.1.1)) },
  )
}

fn decide_credit(
  account: Option(Account),
  open: Int,
  command: CreditCommand,
  _now: Int,
) -> workflow.Decision(Int, Account, Refusal) {
  case command, account {
    _, _ if command.limit < 0 -> workflow.Refuse(InvalidLimit)
    OpenAccount(..), Some(_) -> workflow.Refuse(policy.AccountExists)
    OpenAccount(_, limit), None -> workflow.Accept(limit, Account(limit, 0))
    SetLimit(..), None -> workflow.Refuse(UnknownAccount)
    SetLimit(_, limit), Some(current) ->
      case policy.admit(limit, open, 0) {
        Ok(headroom) -> workflow.Accept(headroom, Account(..current, limit:))
        Error(refusal) -> workflow.Refuse(refusal)
      }
  }
}

fn decide_invoice(
  current: Option(Invoice),
  standing: Option(Standing),
  command: InvoiceCommand,
  _now: Int,
) -> workflow.Decision(InvoiceAnswer, InvoiceChange, Refusal) {
  case command, current, standing {
    Issue(amount:, ..), _, _ if amount <= 0 -> workflow.Refuse(InvalidAmount)
    Issue(..), _, Some(Standing(None, _)) -> workflow.Refuse(UnknownAccount)
    Issue(..), Some(_), _ -> workflow.Refuse(InvoiceExists)
    Issue(account, id, amount, due), None, Some(Standing(Some(limits), open)) ->
      case policy.admit(limits.limit, open, amount) {
        Ok(headroom) ->
          workflow.Accept(
            IssuedWithin(headroom),
            Issued(Invoice(amount, 0, due, Open, Current), account, id),
          )
        Error(refusal) -> workflow.Refuse(refusal)
      }
    // Both ports load the standing for every Issue; the type cannot say so.
    Issue(..), None, None -> panic as "issue without standing"
    Cancel(..), None, _ -> workflow.Refuse(UnknownInvoice)
    Cancel(..), Some(value), _ if value.status != Open ->
      workflow.Refuse(NotOpen)
    Cancel(..), Some(value), _ if value.paid > 0 ->
      workflow.Refuse(PartiallyPaid)
    Cancel(..), Some(value), _ ->
      workflow.Accept(
        Released(value.amount),
        Withdrawn(Invoice(..value, status: Cancelled)),
      )
  }
}

/// Reopening raises the open total as issuing does, so it answers to the
/// same rule.
fn decide_reopen(
  current: Option(Invoice),
  standing: Standing,
  command: Reopen,
  _now: Int,
) -> workflow.Decision(Int, Reopened, Refusal) {
  case current, standing {
    None, _ -> workflow.Refuse(UnknownInvoice)
    Some(_), Standing(None, _) -> workflow.Refuse(UnknownAccount)
    Some(value), _ if value.status != Cancelled -> workflow.Refuse(NotCancelled)
    Some(value), Standing(Some(limits), open) -> {
      let value = Invoice(..value, status: Open)
      let amount = policy.outstanding(value)
      case policy.admit(limits.limit, open, amount) {
        Ok(_) ->
          workflow.Accept(
            amount,
            Reopened(command.account, command.invoice, value),
          )
        Error(refusal) -> workflow.Refuse(refusal)
      }
    }
  }
}

fn decide_payment(
  state: Paying,
  _: Nil,
  command: Pay,
  _now: Int,
) -> workflow.Decision(Receipt, Settlement, Refusal) {
  case state {
    _ if command.amount <= 0 -> workflow.Refuse(InvalidAmount)
    Paying(None, _, _) -> workflow.Refuse(UnknownAccount)
    Paying(_, _, True) -> workflow.Refuse(policy.DuplicatePayment)
    Paying(_, None, _) -> workflow.Refuse(UnknownInvoice)
    Paying(_, Some(invoice), _) if invoice.status != Open ->
      workflow.Refuse(NotOpen)
    Paying(Some(account), Some(invoice), False) -> {
      let #(applied, credited) = policy.split_payment(invoice, command.amount)
      let paid = invoice.paid + applied
      let status = case paid == invoice.amount {
        True -> Paid
        False -> Open
      }
      workflow.Accept(
        Receipt(applied, credited, status == Paid),
        Settlement(
          Account(..account, credit: account.credit + credited),
          Invoice(..invoice, paid:, status:),
          Payment(command.invoice, command.amount, applied),
        ),
      )
    }
  }
}

fn decide_collection(
  current: Option(Invoice),
  _: Nil,
  command: Collect,
  now: Int,
) -> workflow.Decision(Stage, Escalation, Refusal) {
  case current {
    None -> workflow.Refuse(UnknownInvoice)
    Some(value) if value.status != Open -> workflow.Refuse(Settled)
    Some(value) ->
      case command.step, value.stage {
        // Anyone holding the address can submit; the deadline is not private.
        Remind, Current if now >= value.due ->
          workflow.Accept(
            Reminded,
            Escalation(
              command.account,
              command.invoice,
              Invoice(..value, stage: Reminded),
            ),
          )
        MarkOverdue, Reminded if now >= value.due + grace ->
          workflow.Accept(
            Overdue,
            Escalation(
              command.account,
              command.invoice,
              Invoice(..value, stage: Overdue),
            ),
          )
        _, _ -> workflow.Refuse(OutOfStep)
      }
  }
}
