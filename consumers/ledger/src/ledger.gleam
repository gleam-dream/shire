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

import folio/codec
import folio/context
import folio/data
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

pub type Ledger(mode) {
  Ledger(
    definition: context.Definition(mode),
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
  accounts: storage.Table(storage.Whole(storage.Record), String, Account),
  invoices: storage.Groups(String, String, Invoice),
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
pub fn new(name: String) -> Result(Ledger(mode), context.Problem) {
  assemble(name, True)
}

/// The same workflows without the invariant: the negative control, where
/// only the workflows that remember to read `standing` keep the limit.
pub fn without_invariant(
  name: String,
) -> Result(Ledger(mode), context.Problem) {
  assemble(name, False)
}

fn assemble(
  name: String,
  guarded: Bool,
) -> Result(Ledger(mode), context.Problem) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, accounts) =
    storage.records(
      ctx,
      "accounts",
      key_column: "account_id",
      fields: wire.account_fields(),
    )
  let #(ctx, invoices) =
    storage.children(
      ctx,
      "invoices",
      group_column: "account_id",
      parent: accounts,
      key_column: "invoice_id",
      fields: wire.invoice_fields(),
    )
  let #(ctx, payments) =
    storage.children(
      ctx,
      "payments",
      group_column: "account_id",
      parent: accounts,
      key_column: "payment_id",
      fields: wire.payment_fields(),
    )
  let reason = wire.refusal()

  let #(ctx, credit) =
    workflow.at(
      ctx,
      "credit",
      key: fn(c: CreditCommand) { c.account },
      command: wire.credit_command(),
      answer: codec.integer,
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
      answer: codec.integer,
      refusal: reason,
    )

  let crediting =
    workflow.define(
      credit,
      storage.rows(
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
      storage.rows(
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
              collection,
              Collect(account, id, Remind),
              slot: "due",
              due: value.due,
            ),
          ]
          Withdrawn(..) -> [workflow.disarm("due")]
        }
      },
    )

  let paying =
    workflow.define(
      payment,
      storage.rows(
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
      storage.rows(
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

  // Forgetful on purpose: it raises the open total without reading the
  // account's other invoices, so only the invariant can refuse it.
  let reopening =
    workflow.define(
      reopen,
      storage.rows(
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
          account: data.reader(accounts),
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
  exposure: Exposure,
  command: InvoiceCommand,
  _now: Int,
) -> workflow.Decision(InvoiceAnswer, InvoiceChange, Refusal) {
  case command, current, exposure {
    Issue(amount:, ..), _, _ if amount <= 0 -> workflow.Refuse(InvalidAmount)
    Issue(..), _, Known(None, _) -> workflow.Refuse(UnknownAccount)
    Issue(..), Some(_), _ -> workflow.Refuse(InvoiceExists)
    Issue(account, id, amount, due), None, Known(Some(limits), open) ->
      case policy.admit(limits.limit, open, amount) {
        Ok(headroom) ->
          workflow.Accept(
            IssuedWithin(headroom),
            Issued(account, id, Invoice(amount, 0, due, Open, Current)),
          )
        Error(refusal) -> workflow.Refuse(refusal)
      }
    // The loader reads the exposure for every Issue; the type cannot say so.
    Issue(..), None, Unread -> panic as "issue without exposure"
    Cancel(..), None, _ -> workflow.Refuse(UnknownInvoice)
    Cancel(..), Some(value), _ if value.status != Open ->
      workflow.Refuse(NotOpen)
    Cancel(..), Some(value), _ if value.paid > 0 ->
      workflow.Refuse(PartiallyPaid)
    Cancel(account, id), Some(value), _ ->
      workflow.Accept(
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
) -> workflow.Decision(Int, Invoice, Refusal) {
  case current {
    None -> workflow.Refuse(UnknownInvoice)
    Some(value) if value.status != Cancelled -> workflow.Refuse(NotCancelled)
    Some(value) -> workflow.Accept(value.amount, Invoice(..value, status: Open))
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
