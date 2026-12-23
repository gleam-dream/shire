//// The ledger's PostgreSQL ports, over the tables of `priv/migrations`, and
//// the queries that the application runs outside a turn.

import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import ledger.{type Paying, type Ports, type Settlement, Paying, Ports}
import ledger/policy.{
  type Account, type Book, type Invoice, type Standing, Account, Book, Invoice,
  Payment, Standing,
}
import ledger/sql
import ledger/wire.{
  type Close, type Collect, type CreditCommand, type InvoiceCommand, type Pay,
  type Reopen, Cancel, Issue,
}
import pog
import shire/port.{
  type Db, type Failure, type Port, type Postgres, type Reading, type Step,
  type Writing,
}

pub fn ports() -> Ports(Postgres) {
  Ports(
    credit: port.postgres(
      load: fn(db, c: CreditCommand) {
        use standing <- result.map(standing(db, c.account))
        #(standing.account, standing.open)
      },
      save: fn(db, s) { put_account(db, s.command.account, s.change) },
    ),
    invoice: port.postgres(
      load: fn(db, c: InvoiceCommand) {
        use invoice <- result.try(invoice(db, c.account, c.invoice))
        case c {
          Issue(..) -> {
            use standing <- result.map(standing(db, c.account))
            #(invoice, Some(standing))
          }
          Cancel(..) -> Ok(#(invoice, None))
        }
      },
      save: fn(db, s: Step(InvoiceCommand, Option(Invoice), Invoice)) {
        put_invoice(db, s.command.account, s.command.invoice, s.change)
      },
    ),
    payment: port.postgres(
      load: fn(db, c: Pay) {
        use account <- result.try(account(db, c.account))
        use invoice <- result.try(invoice(db, c.account, c.invoice))
        use payment <- result.map(
          port.one(db, sql.payment_exists(_, c.account, c.payment)),
        )
        #(Paying(account, invoice, payment.found), Nil)
      },
      save: fn(db, s: Step(Pay, Paying, Settlement)) {
        let c = s.command
        // Every turn writes an invoice before its account, which the trigger
        // behind the credit limit writes too.
        use _ <- result.try(put_invoice(
          db,
          c.account,
          c.invoice,
          s.change.invoice,
        ))
        use _ <- result.try(case s.after.account == s.before.account {
          True -> Ok(Nil)
          False -> put_account(db, c.account, s.change.account)
        })
        let Payment(invoice, amount, applied) = s.change.payment
        port.wrote(
          db,
          sql.add_payment(_, c.account, c.payment, invoice, amount, applied),
          rows: 1,
        )
      },
    ),
    collection: port.postgres(
      load: fn(db, c: Collect) {
        use invoice <- result.map(invoice(db, c.account, c.invoice))
        #(invoice, Nil)
      },
      save: fn(db, s: Step(Collect, Option(Invoice), Invoice)) {
        put_invoice(db, s.command.account, s.command.invoice, s.change)
      },
    ),
    reopen: reopen(load_reopen),
    closing: port.postgres(
      load: fn(db, c: Close) {
        use standing <- result.map(standing(db, c.account))
        #(standing.account, standing.open)
      },
      save: fn(db, s: Step(Close, Option(Account), Nil)) {
        port.wrote(db, sql.close(_, s.command.account), rows: 1)
      },
    ),
  )
}

/// The `reopen` port over another load, which only a test needs.
pub fn reopen(
  load: fn(Db(Reading), Reopen) -> Result(#(Option(Invoice), Standing), Failure),
) -> Port(Postgres, Reopen, Option(Invoice), Standing, Invoice) {
  port.postgres(load:, save: fn(db, s: Step(Reopen, Option(Invoice), Invoice)) {
    put_invoice(db, s.command.account, s.command.invoice, s.change)
  })
}

pub fn load_reopen(
  db: Db(Reading),
  c: Reopen,
) -> Result(#(Option(Invoice), Standing), Failure) {
  use invoice <- result.try(invoice(db, c.account, c.invoice))
  use standing <- result.map(standing(db, c.account))
  #(invoice, standing)
}

/// The read behind the credit limit, for every workflow that can break it.
fn standing(db: Db(access), account: String) -> Result(Standing, Failure) {
  use row <- result.map(port.optional(db, sql.standing(_, account)))
  case row {
    Some(row) ->
      Standing(Some(Account(row.limit_cents, row.credit_cents)), row.open_cents)
    // The schema keeps invoices under an existing account.
    None -> Standing(None, 0)
  }
}

pub fn account(db: Db(access), id: String) -> Result(Option(Account), Failure) {
  use row <- result.map(port.optional(db, sql.account(_, id)))
  use row <- option.map(row)
  Account(row.limit_cents, row.credit_cents)
}

pub fn invoice(
  db: Db(access),
  account: String,
  id: String,
) -> Result(Option(Invoice), Failure) {
  use row <- result.map(port.optional(db, sql.invoice(_, account, id)))
  use row <- option.map(row)
  Invoice(
    amount: row.amount_cents,
    paid: row.paid_cents,
    due: row.due_at,
    status: status(row.status),
    stage: stage(row.stage),
  )
}

fn put_account(
  db: Db(Writing),
  id: String,
  account: Account,
) -> Result(Nil, Failure) {
  port.wrote(db, sql.put_account(_, id, account.limit, account.credit), rows: 1)
}

fn put_invoice(
  db: Db(Writing),
  account: String,
  id: String,
  invoice: Invoice,
) -> Result(Nil, Failure) {
  let status = case invoice.status {
    policy.Open -> sql.Open
    policy.Paid -> sql.Paid
    policy.Cancelled -> sql.Cancelled
  }
  let stage = case invoice.stage {
    policy.Current -> sql.Current
    policy.Reminded -> sql.Reminded
    policy.Overdue -> sql.Overdue
  }
  port.wrote(
    db,
    sql.put_invoice(
      _,
      account,
      id,
      invoice.amount,
      invoice.paid,
      invoice.due,
      status,
      stage,
    ),
    rows: 1,
  )
}

fn status(status: sql.InvoiceStatus) -> policy.Status {
  case status {
    sql.Open -> policy.Open
    sql.Paid -> policy.Paid
    sql.Cancelled -> policy.Cancelled
  }
}

fn stage(stage: sql.CollectionStage) -> policy.Stage {
  case stage {
    sql.Current -> policy.Current
    sql.Reminded -> policy.Reminded
    sql.Overdue -> policy.Overdue
  }
}

/// An account's whole book, outside any turn. Its three queries see a turn
/// that commits between them.
pub fn book(
  db: pog.Connection,
  id: String,
) -> Result(Option(Book), pog.QueryError) {
  use accounts <- result.try(sql.account(db, id))
  use invoices <- result.try(sql.invoices(db, id))
  use payments <- result.map(sql.payments(db, id))
  use account <- option.map(option.from_result(list.first(accounts.rows)))
  Book(
    account: Account(account.limit_cents, account.credit_cents),
    invoices: dict.from_list(
      list.map(invoices.rows, fn(row) {
        #(
          row.id,
          Invoice(
            amount: row.amount_cents,
            paid: row.paid_cents,
            due: row.due_at,
            status: status(row.status),
            stage: stage(row.stage),
          ),
        )
      }),
    ),
    payments: dict.from_list(
      list.map(payments.rows, fn(row) {
        #(row.id, Payment(row.invoice_id, row.amount_cents, row.applied_cents))
      }),
    ),
  )
}
