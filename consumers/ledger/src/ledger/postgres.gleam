//// The ledger's PostgreSQL ports, over the tables of `priv/migrations`, and
//// the queries that the application runs outside a turn.

import folio/port.{type Failure, type Port, type Postgres, type Step}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import ledger.{
  type Escalation, type InvoiceChange, type Paying, type Ports, type Reopened,
  type Settlement, Paying, Ports,
}
import ledger/policy.{
  type Account, type Book, type Invoice, type Standing, Account, Book, Invoice,
  Payment, Standing,
}
import ledger/sql
import ledger/wire.{
  type Collect, type CreditCommand, type InvoiceCommand, type Pay, type Reopen,
  Cancel, Issue,
}
import pog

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
      save: fn(db, s: Step(InvoiceCommand, Option(Invoice), InvoiceChange)) {
        put_invoice(db, s.command.account, s.command.invoice, s.change.value)
      },
    ),
    payment: port.postgres(
      load: fn(db, c: Pay) {
        use account <- result.try(account(db, c.account))
        use invoice <- result.try(invoice(db, c.account, c.invoice))
        use payment <- result.map(
          port.one(sql.payment_exists(db, c.account, c.payment)),
        )
        #(Paying(account, invoice, payment.found), Nil)
      },
      save: fn(db, s: Step(Pay, Paying, Settlement)) {
        let c = s.command
        // Most payments leave the account as it is, and then do not disturb
        // the turns that read it.
        use _ <- result.try(case s.after.account == s.before.account {
          True -> Ok(Nil)
          False -> put_account(db, c.account, s.change.account)
        })
        use _ <- result.try(put_invoice(
          db,
          c.account,
          c.invoice,
          s.change.invoice,
        ))
        let Payment(invoice, amount, applied) = s.change.payment
        use amount <- result.try(port.bigint(amount))
        use applied <- result.try(port.bigint(applied))
        sql.add_payment(db, c.account, c.payment, invoice, amount, applied)
        |> port.wrote(rows: 1)
      },
    ),
    collection: port.postgres(
      load: fn(db, c: Collect) {
        use invoice <- result.map(invoice(db, c.account, c.invoice))
        #(invoice, Nil)
      },
      save: fn(db, s: Step(Collect, Option(Invoice), Escalation)) {
        put_invoice(db, s.command.account, s.command.invoice, s.change.value)
      },
    ),
    reopen: reopen(load_reopen),
  )
}

/// The `reopen` port over another load, which only a test needs.
pub fn reopen(
  load: fn(pog.Connection, Reopen) ->
    Result(#(Option(Invoice), Standing), Failure),
) -> Port(Postgres, Reopen, Option(Invoice), Standing, Reopened) {
  port.postgres(load:, save: fn(db, s: Step(Reopen, Option(Invoice), Reopened)) {
    put_invoice(db, s.command.account, s.command.invoice, s.change.value)
  })
}

pub fn load_reopen(
  db: pog.Connection,
  c: Reopen,
) -> Result(#(Option(Invoice), Standing), Failure) {
  use invoice <- result.try(invoice(db, c.account, c.invoice))
  use standing <- result.map(standing(db, c.account))
  #(invoice, standing)
}

/// The read behind the credit limit, for every workflow that can break it.
fn standing(db: pog.Connection, account: String) -> Result(Standing, Failure) {
  use row <- result.map(port.optional(sql.standing(db, account)))
  case row {
    Some(row) ->
      Standing(Some(Account(row.limit_cents, row.credit_cents)), row.open_cents)
    // The schema keeps invoices under an existing account.
    None -> Standing(None, 0)
  }
}

pub fn account(
  db: pog.Connection,
  id: String,
) -> Result(Option(Account), Failure) {
  use row <- result.map(port.optional(sql.account(db, id)))
  use row <- option.map(row)
  Account(row.limit_cents, row.credit_cents)
}

pub fn invoice(
  db: pog.Connection,
  account: String,
  id: String,
) -> Result(Option(Invoice), Failure) {
  use row <- result.map(port.optional(sql.invoice(db, account, id)))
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
  db: pog.Connection,
  id: String,
  account: Account,
) -> Result(Nil, Failure) {
  use limit <- result.try(port.bigint(account.limit))
  use credit <- result.try(port.bigint(account.credit))
  port.wrote(sql.put_account(db, id, limit, credit), rows: 1)
}

fn put_invoice(
  db: pog.Connection,
  account: String,
  id: String,
  invoice: Invoice,
) -> Result(Nil, Failure) {
  use amount <- result.try(port.bigint(invoice.amount))
  use paid <- result.try(port.bigint(invoice.paid))
  use due <- result.try(port.bigint(invoice.due))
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
  sql.put_invoice(db, account, id, amount, paid, due, status, stage)
  |> port.wrote(rows: 1)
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
