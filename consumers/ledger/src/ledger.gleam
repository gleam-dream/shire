//// One company's receivables as a Folio context rooted on the account id.
////
//// Four workflows write overlapping rows of three relational tables:
////
//// - `credit` opens an account and changes its limit (accounts row);
//// - `invoice` issues and cancels invoices (invoices rows) and owns the
////   due-date deadline;
//// - `payment` records payments (payments rows), settles invoices and turns
////   over-payment into account credit (invoices and accounts rows);
//// - `collection` is the deadline target: reminder, then overdue
////   (invoices rows);
//// - `reopen` reopens a cancelled invoice (invoices rows). It deliberately
////   reads only its own invoice: the negative control for the invariant.
////
//// The shared rule, `policy.admit`, is declared once as the context
//// invariant `credit_limit` over one read, `standing`, of the account and
//// all its invoices. The runtime checks it after any turn that writes an
//// account or one of its invoices, whatever the workflow. `credit` and
//// `invoice` still read `standing` themselves, but only to answer with a
//// typed `OverLimit` refusal or the remaining headroom.

import folio
import folio/codec
import folio/context
import folio/data
import folio/mapping
import folio/storage
import folio/workflow.{type Address}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import ledger/policy.{
  type Account, type Invoice, type Refusal, type Stage, Account, Cancelled,
  Current, InvalidAmount, InvalidLimit, Invoice, InvoiceExists, NotCancelled,
  NotOpen, Open, OutOfStep, Overdue, Paid, PartiallyPaid, Reminded, Settled,
  UnknownAccount, UnknownInvoice,
}
import ledger/wire.{
  type Collect, type CreditCommand, type InvoiceAnswer, type InvoiceCommand,
  type Pay, type Payment, type Receipt, type Reopen, Cancel, Collect, Issue,
  IssuedWithin, MarkOverdue, OpenAccount, Payment, Receipt, Released, Remind,
  SetLimit,
}

/// Ticks between the reminder and the overdue escalation.
pub const grace = 1000

/// An account's invoices are read as one group to compute the open total.
/// Reading more than this many rows is a fault, not a refusal.
pub const history_limit = 1000

pub type Ledger {
  Ledger(
    definition: context.Definition,
    credit: Address(CreditCommand, Int, Refusal),
    invoice: Address(InvoiceCommand, InvoiceAnswer, Refusal),
    payment: Address(Pay, Receipt, Refusal),
    collection: Address(Collect, Stage, Refusal),
    reopen: Address(Reopen, Int, Refusal),
    account: fn(String) -> data.Read(Option(Account)),
    invoices: fn(String) -> data.Read(List(#(String, Invoice))),
    payments: fn(String) -> data.Read(List(#(String, Payment))),
  )
}

/// What `credit` and `invoice` know about an account before deciding.
pub type Exposure {
  /// The command does not need the account's exposure.
  Unread
  Known(account: Option(Account), open: Int)
}

pub type InvoiceChange {
  Issued(account: String, invoice: String, value: Invoice)
  Withdrawn(account: String, invoice: String, value: Invoice)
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

/// The name a breach of the credit limit is recorded under.
pub const credit_limit = "credit_limit"

/// The one read behind the shared rule: the account cell and the open
/// total over every invoice of the account, observed as a predicate.
fn standing(
  accounts: data.Table(String, Account),
  invoices: data.Groups(String, String, Invoice),
  account: String,
) -> data.Read(#(data.Cell(Account), Int)) {
  use cell <- data.read(data.get(accounts, account))
  use rows <- data.read(data.at_most(
    data.within(invoices, account),
    history_limit,
  ))
  data.yield(#(cell, policy.open_total(list.map(rows, fn(row) { row.1 }))))
}

/// The ledger, with the credit limit declared as a context invariant.
pub fn new(name: String) -> Result(Ledger, folio.Problem) {
  assemble(name, True)
}

/// The same workflows without the invariant: the negative control, where
/// only the workflows that remember to read `standing` keep the limit.
pub fn without_invariant(name: String) -> Result(Ledger, folio.Problem) {
  assemble(name, False)
}

fn assemble(name: String, guarded: Bool) -> Result(Ledger, folio.Problem) {
  let ctx = context.rooted(name, codec.text)
  let accounts =
    storage.records(ctx, "accounts", "account_id", wire.account_fields())
  let invoices =
    storage.children(
      ctx,
      "invoices",
      "account_id",
      accounts,
      "invoice_id",
      wire.invoice_fields(),
    )
  let payments =
    storage.children(
      ctx,
      "payments",
      "account_id",
      accounts,
      "payment_id",
      wire.payment_fields(),
    )
  let reason = wire.refusal()

  let credit =
    workflow.at(
      ctx,
      "credit",
      fn(c: CreditCommand) { c.account },
      wire.credit_command(),
      codec.integer,
      reason,
    )
  let invoice =
    workflow.under(
      ctx,
      "invoice",
      codec.text,
      fn(c: InvoiceCommand) { #(c.account, c.invoice) },
      wire.invoice_command(),
      wire.invoice_answer(),
      reason,
    )
  let payment =
    workflow.under(
      ctx,
      "payment",
      codec.text,
      fn(c: Pay) { #(c.account, c.invoice) },
      wire.pay(),
      wire.receipt(),
      reason,
    )
  let collection =
    workflow.under(
      ctx,
      "collection",
      codec.text,
      fn(c: Collect) { #(c.account, c.invoice) },
      wire.collect(),
      wire.stage(),
      reason,
    )

  let reopen =
    workflow.under(
      ctx,
      "reopen",
      codec.text,
      fn(c: Reopen) { #(c.account, c.invoice) },
      wire.reopen(),
      codec.integer,
      reason,
    )

  let crediting =
    workflow.define(
      credit,
      mapping.rows(
        load: fn(c: CreditCommand) { standing(accounts, invoices, c.account) },
        project: fn(rows) { #(data.value(rows.0), rows.1) },
        save: fn(rows, _, account) { [data.put(rows.0, account)] },
      ),
      decide: decide_credit,
      evolve: fn(_, account) { Some(account) },
      react: fn(_, _, _) { [] },
    )

  let invoicing =
    workflow.define(
      invoice,
      mapping.rows(
        load: fn(c: InvoiceCommand) {
          use cell <- data.read(data.get(
            data.within(invoices, c.account),
            c.invoice,
          ))
          case c {
            Issue(..) -> {
              use #(account, open) <- data.read(standing(
                accounts,
                invoices,
                c.account,
              ))
              data.yield(#(cell, Known(data.value(account), open)))
            }
            Cancel(..) -> data.yield(#(cell, Unread))
          }
        },
        project: fn(rows) { #(data.value(rows.0), rows.1) },
        save: fn(rows, _, change: InvoiceChange) {
          [data.put(rows.0, change.value)]
        },
      ),
      decide: decide_invoice,
      evolve: fn(_, change: InvoiceChange) { Some(change.value) },
      react: fn(_, change, _) {
        case change {
          Issued(account, id, value) -> [
            workflow.arm(
              "due",
              value.due,
              collection,
              Collect(account, id, Remind),
            ),
          ]
          Withdrawn(..) -> [workflow.disarm("due")]
        }
      },
    )

  let paying =
    workflow.define(
      payment,
      mapping.rows(
        load: fn(c: Pay) {
          use account <- data.read(data.get(accounts, c.account))
          use invoice <- data.read(data.get(
            data.within(invoices, c.account),
            c.invoice,
          ))
          use recorded <- data.read(data.get(
            data.within(payments, c.account),
            c.payment,
          ))
          data.yield(#(account, invoice, recorded))
        },
        project: fn(rows) {
          #(
            Paying(
              data.value(rows.0),
              data.value(rows.1),
              option.is_some(data.value(rows.2)),
            ),
            Nil,
          )
        },
        save: fn(rows, _, s: Settlement) {
          [
            data.put(rows.0, s.account),
            data.put(rows.1, s.invoice),
            data.put(rows.2, s.payment),
          ]
        },
      ),
      decide: decide_payment,
      evolve: fn(_, s: Settlement) {
        Paying(Some(s.account), Some(s.invoice), True)
      },
      react: fn(_, _, _) { [] },
    )

  let collecting =
    workflow.define(
      collection,
      mapping.rows(
        load: fn(c: Collect) {
          data.get(data.within(invoices, c.account), c.invoice)
        },
        project: fn(cell) { #(data.value(cell), Nil) },
        save: fn(cell, _, e: Escalation) { [data.put(cell, e.value)] },
      ),
      decide: decide_collection,
      evolve: fn(_, e: Escalation) { Some(e.value) },
      react: fn(_, e: Escalation, _) {
        case e.value.stage {
          Reminded -> [
            workflow.arm(
              "overdue",
              e.value.due + grace,
              collection,
              Collect(e.account, e.invoice, MarkOverdue),
            ),
          ]
          Current | Overdue -> []
        }
      },
    )

  // Forgetful on purpose: it raises the open total without reading the
  // account's other invoices, so only the invariant can refuse it.
  let reopening =
    workflow.define(
      reopen,
      mapping.rows(
        load: fn(c: Reopen) {
          data.get(data.within(invoices, c.account), c.invoice)
        },
        project: fn(cell) { #(data.value(cell), Nil) },
        save: fn(cell, _, value: Invoice) { [data.put(cell, value)] },
      ),
      decide: decide_reopen,
      evolve: fn(_, value) { Some(value) },
      react: fn(_, _, _) { [] },
    )

  let builder =
    ctx
    |> context.storage([
      storage.define(accounts),
      storage.grouped(invoices),
      storage.grouped(payments),
    ])
    |> context.workflow(crediting)
    |> context.workflow(invoicing)
    |> context.workflow(paying)
    |> context.workflow(collecting)
    |> context.workflow(reopening)
  let builder = case guarded {
    False -> builder
    True ->
      context.invariant(
        builder,
        name: credit_limit,
        over: fn(account) {
          use #(cell, open) <- data.map(standing(accounts, invoices, account))
          #(data.value(cell), open)
        },
        holds: fn(seen) {
          case seen {
            #(Some(account), open) ->
              result.is_ok(policy.admit(account.limit, open, 0))
            // References already keep invoices under an existing account.
            #(None, open) -> open == 0
          }
        },
        guards: [storage.by_key(accounts), storage.by_group(invoices)],
      )
  }
  case context.build(builder) {
    Ok(definition) ->
      Ok(
        Ledger(
          definition:,
          credit:,
          invoice:,
          payment:,
          collection:,
          reopen:,
          account: storage.read(accounts),
          invoices: fn(account) { data.all(data.within(invoices, account)) },
          payments: fn(account) { data.all(data.within(payments, account)) },
        ),
      )
    Error(problem) -> Error(problem)
  }
}

fn decide_credit(
  account: Option(Account),
  open: Int,
  command: CreditCommand,
  _now: Int,
) -> folio.Decision(Account, Int, Refusal) {
  case command, account {
    _, _ if command.limit < 0 -> folio.Refuse(InvalidLimit)
    OpenAccount(..), Some(_) -> folio.Refuse(policy.AccountExists)
    OpenAccount(_, limit), None -> folio.Accept(limit, Account(limit, 0))
    SetLimit(..), None -> folio.Refuse(UnknownAccount)
    SetLimit(_, limit), Some(current) ->
      case policy.admit(limit, open, 0) {
        Ok(headroom) -> folio.Accept(headroom, Account(..current, limit:))
        Error(refusal) -> folio.Refuse(refusal)
      }
  }
}

fn decide_invoice(
  current: Option(Invoice),
  exposure: Exposure,
  command: InvoiceCommand,
  _now: Int,
) -> folio.Decision(InvoiceChange, InvoiceAnswer, Refusal) {
  case command, current, exposure {
    Issue(amount:, ..), _, _ if amount <= 0 -> folio.Refuse(InvalidAmount)
    Issue(..), _, Known(None, _) -> folio.Refuse(UnknownAccount)
    Issue(..), Some(_), _ -> folio.Refuse(InvoiceExists)
    Issue(account, id, amount, due), None, Known(Some(limits), open) ->
      case policy.admit(limits.limit, open, amount) {
        Ok(headroom) ->
          folio.Accept(
            IssuedWithin(headroom),
            Issued(account, id, Invoice(amount, 0, due, Open, Current)),
          )
        Error(refusal) -> folio.Refuse(refusal)
      }
    // The loader reads the exposure for every Issue; the type cannot say so.
    Issue(..), None, Unread -> panic as "issue without exposure"
    Cancel(..), None, _ -> folio.Refuse(UnknownInvoice)
    Cancel(..), Some(value), _ if value.status != Open -> folio.Refuse(NotOpen)
    Cancel(..), Some(value), _ if value.paid > 0 -> folio.Refuse(PartiallyPaid)
    Cancel(account, id), Some(value), _ ->
      folio.Accept(
        Released(value.amount),
        Withdrawn(account, id, Invoice(..value, status: Cancelled)),
      )
  }
}

fn decide_reopen(
  current: Option(Invoice),
  _: Nil,
  _: Reopen,
  _now: Int,
) -> folio.Decision(Invoice, Int, Refusal) {
  case current {
    None -> folio.Refuse(UnknownInvoice)
    Some(value) if value.status != Cancelled -> folio.Refuse(NotCancelled)
    Some(value) -> folio.Accept(value.amount, Invoice(..value, status: Open))
  }
}

fn decide_payment(
  state: Paying,
  _: Nil,
  command: Pay,
  _now: Int,
) -> folio.Decision(Settlement, Receipt, Refusal) {
  case state {
    _ if command.amount <= 0 -> folio.Refuse(InvalidAmount)
    Paying(None, _, _) -> folio.Refuse(UnknownAccount)
    Paying(_, _, True) -> folio.Refuse(policy.DuplicatePayment)
    Paying(_, None, _) -> folio.Refuse(UnknownInvoice)
    Paying(_, Some(invoice), _) if invoice.status != Open ->
      folio.Refuse(NotOpen)
    Paying(Some(account), Some(invoice), False) -> {
      let #(applied, credited) = policy.split_payment(invoice, command.amount)
      let paid = invoice.paid + applied
      let status = case paid == invoice.amount {
        True -> Paid
        False -> Open
      }
      folio.Accept(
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
) -> folio.Decision(Escalation, Stage, Refusal) {
  case current {
    None -> folio.Refuse(UnknownInvoice)
    Some(value) if value.status != Open -> folio.Refuse(Settled)
    Some(value) ->
      case command.step, value.stage {
        // Anyone holding the address can submit; the deadline is not private.
        Remind, Current if now >= value.due ->
          folio.Accept(
            Reminded,
            Escalation(
              command.account,
              command.invoice,
              Invoice(..value, stage: Reminded),
            ),
          )
        MarkOverdue, Reminded if now >= value.due + grace ->
          folio.Accept(
            Overdue,
            Escalation(
              command.account,
              command.invoice,
              Invoice(..value, stage: Overdue),
            ),
          )
        _, _ -> folio.Refuse(OutOfStep)
      }
  }
}
