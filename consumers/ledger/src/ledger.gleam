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
//// The shared rule, `policy.admit`, spans all invoices of an account. The
//// three workflows that can break it, `credit`, `invoice` and `reopen`, load
//// the account's `Standing` in their own turn and decide from it, so they
//// refuse with the numbers. PostgreSQL's serializable transactions then refuse
//// two turns that each fit but together do not.
////
//// Behind them the database keeps the rule for every writer, also for one that
//// forgets to load the total: a trigger counts what each account owes, and the
//// constraint `accounts_within_limit` holds that to the limit. `reopen` names
//// the constraint, so there it is a refusal. Anywhere else it is a fault.
////
//// The rules are here, once. `ledger/memory` and `ledger/postgres` hold the
//// ports.

import folio/codec
import folio/context
import folio/port.{type Port}
import folio/workflow.{type Address}
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/timestamp.{type Timestamp}
import ledger/moment
import ledger/policy.{
  type Account, type Invoice, type Payment, type Refusal, type Stage,
  type Standing, Account, Cancelled, Current, InvalidAmount, InvalidLimit,
  Invoice, InvoiceExists, NotCancelled, NotOpen, Open, OutOfStep, OverLimit,
  Overdue, Paid, PartiallyPaid, Payment, Reminded, Settled, Standing,
  UnknownAccount, UnknownInvoice, most,
}
import ledger/wire.{
  type Close, type Collect, type CreditCommand, type InvoiceAnswer,
  type InvoiceCommand, type Pay, type Receipt, type Reopen, Cancel, Collect,
  Issue, IssuedWithin, MarkOverdue, OpenAccount, Receipt, Released, Remind,
  SetLimit,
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
    closing: Address(Close, Nil, Refusal),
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
      Invoice,
    ),
    payment: Port(mode, Pay, Paying, Nil, Settlement),
    collection: Port(mode, Collect, Option(Invoice), Nil, Invoice),
    reopen: Port(mode, Reopen, Option(Invoice), Standing, Invoice),
    /// The fact is the open total.
    closing: Port(mode, Close, Option(Account), Int, Nil),
  )
}

pub type Paying {
  Paying(account: Option(Account), invoice: Option(Invoice), recorded: Bool)
}

pub type Settlement {
  Settlement(account: Account, invoice: Invoice, payment: Payment)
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
  let #(ctx, closing) =
    workflow.at(
      ctx,
      "closing",
      key: fn(c: Close) { c.account },
      command: wire.close(),
      answer: codec.unit,
      refusal: reason,
    )

  let #(ctx, due) = workflow.deadline(ctx, "due", of: invoice, to: collection)
  let #(ctx, overdue) =
    workflow.deadline(ctx, "overdue", of: collection, to: collection)
  let #(ctx, again) =
    workflow.deadline(ctx, "collect", of: reopen, to: collection)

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
      react: fn(_, _) { [] },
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
      evolve: fn(_, next) { Some(next) },
      react: fn(s, _) {
        case s.command {
          Issue(account:, invoice:, ..) -> [
            workflow.arm(
              due,
              Collect(account, invoice, Remind),
              due: moment.timestamp(s.change.due),
            ),
          ]
          Cancel(..) -> [workflow.disarm(due)]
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
      react: fn(_, _) { [] },
    )
  let collecting =
    workflow.define(
      collection,
      ports.collection |> port.recorded(state: one_invoice, facts: codec.unit),
      decide: decide_collection,
      evolve: fn(_, next) { Some(next) },
      react: fn(s, _) {
        case s.change.stage {
          Reminded -> [
            workflow.arm(
              overdue,
              Collect(s.command.account, s.command.invoice, MarkOverdue),
              due: moment.timestamp(s.change.due + grace),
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
      evolve: fn(_, next) { Some(next) },
      // This deadline is not the one of `invoice`: a later cancellation cannot
      // disarm it, and `collection` then refuses the step.
      react: fn(s, _) {
        case s.change.stage {
          Current -> [
            workflow.arm(
              again,
              Collect(s.command.account, s.command.invoice, Remind),
              due: moment.timestamp(s.change.due),
            ),
          ]
          Reminded -> [
            workflow.arm(
              again,
              Collect(s.command.account, s.command.invoice, MarkOverdue),
              due: moment.timestamp(s.change.due + grace),
            ),
          ]
          Overdue -> []
        }
      },
    )
  let closes =
    workflow.define(
      closing,
      ports.closing
        |> port.recorded(
          state: codec.option(wire.account()),
          facts: codec.integer,
        ),
      decide: fn(account, open, _, _) {
        case account, policy.admit(0, open, 0) {
          None, _ -> workflow.Refuse(UnknownAccount)
          _, Error(refusal) -> workflow.Refuse(refusal)
          Some(_), Ok(_) -> workflow.Accept(Nil, Nil)
        }
      },
      evolve: fn(_, _) { None },
      react: fn(_, _) { [] },
    )
  use definition <- result.map(
    ctx
    |> context.workflow(crediting)
    |> context.workflow(invoicing)
    |> context.workflow(paying)
    |> context.workflow(collecting)
    |> context.workflow(reopening)
    |> context.workflow(closes)
    |> context.build,
  )
  Ledger(
    definition:,
    credit:,
    invoice:,
    payment:,
    collection:,
    reopen:,
    closing:,
  )
}

/// Whether a command concerns this account, for `runtime.erase`. A workflow
/// that is not listed answers `Error(Nil)`, and the erasure then names it.
pub fn about(
  account: String,
) -> fn(String, String, Timestamp) -> Result(Bool, Nil) {
  fn(workflow, command, _) {
    case workflow {
      "credit" -> read(command, wire.credit_command(), fn(c) { c.account })
      "invoice" -> read(command, wire.invoice_command(), fn(c) { c.account })
      "payment" -> read(command, wire.pay(), fn(c) { c.account })
      "collection" -> read(command, wire.collect(), fn(c) { c.account })
      "reopen" -> read(command, wire.reopen(), fn(c) { c.account })
      "closing" -> read(command, wire.close(), fn(c) { c.account })
      _ -> Error(Nil)
    }
    |> result.map(fn(named) { named == account })
  }
}

fn read(
  command: String,
  codec: codec.Codec(c),
  account: fn(c) -> String,
) -> Result(String, Nil) {
  codec.decode(codec, command) |> result.map(account)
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
  _now: Timestamp,
) -> workflow.Decision(Int, Account, Refusal) {
  case command, account {
    _, _ if command.limit < 0 || command.limit > most ->
      workflow.Refuse(InvalidLimit)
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
  _now: Timestamp,
) -> workflow.Decision(InvoiceAnswer, Invoice, Refusal) {
  case command, current, standing {
    // `react` adds `grace` to a due time only once that has passed.
    Issue(amount:, due:, ..), _, _
      if amount <= 0 || amount > most || due < 0 || due > most
    -> workflow.Refuse(InvalidAmount)
    Issue(..), _, Some(Standing(None, _)) -> workflow.Refuse(UnknownAccount)
    Issue(..), Some(_), _ -> workflow.Refuse(InvoiceExists)
    Issue(amount:, due:, ..), None, Some(Standing(Some(limits), open)) ->
      case policy.admit(limits.limit, open, amount) {
        Ok(headroom) ->
          workflow.Accept(
            IssuedWithin(headroom),
            Invoice(amount, 0, due, Open, Current),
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
        Invoice(..value, status: Cancelled),
      )
  }
}

/// Reopening raises the open total as issuing does, so it answers to the
/// same rule.
fn decide_reopen(
  current: Option(Invoice),
  standing: Standing,
  _: Reopen,
  _now: Timestamp,
) -> workflow.Decision(Int, Invoice, Refusal) {
  case current, standing {
    None, _ -> workflow.Refuse(UnknownInvoice)
    Some(_), Standing(None, _) -> workflow.Refuse(UnknownAccount)
    Some(value), _ if value.status != Cancelled -> workflow.Refuse(NotCancelled)
    Some(value), Standing(Some(limits), open) -> {
      let value = Invoice(..value, status: Open)
      let amount = policy.outstanding(value)
      case policy.admit(limits.limit, open, amount) {
        Ok(_) ->
          workflow.Accept(amount, value)
          |> workflow.Unless(
            constraint: "accounts_within_limit",
            refusal: OverLimit(open, limits.limit),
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
  _now: Timestamp,
) -> workflow.Decision(Receipt, Settlement, Refusal) {
  case state {
    _ if command.amount <= 0 || command.amount > most ->
      workflow.Refuse(InvalidAmount)
    Paying(None, _, _) -> workflow.Refuse(UnknownAccount)
    Paying(_, _, True) -> workflow.Refuse(policy.DuplicatePayment)
    Paying(_, None, _) -> workflow.Refuse(UnknownInvoice)
    Paying(_, Some(invoice), _) if invoice.status != Open ->
      workflow.Refuse(NotOpen)
    Paying(Some(account), Some(invoice), False) -> {
      let #(applied, credited) = policy.split_payment(invoice, command.amount)
      let credit = account.credit + credited
      let paid = invoice.paid + applied
      let status = case paid == invoice.amount {
        True -> Paid
        False -> Open
      }
      case credit <= most {
        False -> workflow.Refuse(InvalidAmount)
        True ->
          workflow.Accept(
            Receipt(applied, credited, status == Paid),
            Settlement(
              Account(..account, credit:),
              Invoice(..invoice, paid:, status:),
              Payment(command.invoice, command.amount, applied),
            ),
          )
      }
    }
  }
}

fn decide_collection(
  current: Option(Invoice),
  _: Nil,
  command: Collect,
  now: Timestamp,
) -> workflow.Decision(Stage, Invoice, Refusal) {
  let now = moment.unix(now)
  case current {
    None -> workflow.Refuse(UnknownInvoice)
    Some(value) if value.status != Open -> workflow.Refuse(Settled)
    Some(value) ->
      case command.step, value.stage {
        // Anyone holding the address can submit; the deadline is not private.
        Remind, Current if now >= value.due ->
          workflow.Accept(Reminded, Invoice(..value, stage: Reminded))
        MarkOverdue, Reminded if now >= value.due + grace ->
          workflow.Accept(Overdue, Invoice(..value, stage: Overdue))
        _, _ -> workflow.Refuse(OutOfStep)
      }
  }
}
