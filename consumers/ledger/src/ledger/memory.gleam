//// The ledger's memory ports, over a book per account. Tests and simulation
//// use them.

import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import ledger.{type Paying, type Ports, type Settlement, Paying, Ports}
import ledger/policy.{
  type Account, type Book, type Invoice, type Standing, Book, Standing,
}
import ledger/wire.{
  type Close, type Collect, type CreditCommand, type InvoiceCommand, type Pay,
  type Reopen, Cancel, Issue,
}
import shire/port.{type Memory, type Port, type Step}

pub type Books =
  Dict(String, Book)

/// The ports, over books that keep the credit limit as the tables do. A port
/// that is added to `Ports` does not compile here until it has its line.
pub fn ports() -> Ports(Memory(Books)) {
  let Ports(credit:, invoice:, payment:, collection:, reopen:, closing:) =
    unkept()
  Ports(
    credit: within_limits(credit),
    invoice: within_limits(invoice),
    payment: within_limits(payment),
    collection: within_limits(collection),
    reopen: within_limits(reopen),
    closing: within_limits(closing),
  )
}

/// The constraint `accounts_within_limit` of the tables.
pub fn within_limits(
  port: Port(Memory(Books), c, s, f, d),
) -> Port(Memory(Books), c, s, f, d) {
  use books: Books <- port.constrained(port)
  let over = fn(book: Book) { policy.open_total(book) > book.account.limit }
  case list.any(dict.values(books), over) {
    True -> Error("accounts_within_limit")
    False -> Ok(Nil)
  }
}

/// The ports over books that nothing keeps, which only a test needs.
pub fn unkept() -> Ports(Memory(Books)) {
  Ports(
    credit: port.memory(
      load: fn(books, c: CreditCommand) {
        let standing = standing(books, c.account)
        #(standing.account, standing.open)
      },
      save: fn(books, s) { put_account(books, s.command.account, s.change) },
    ),
    invoice: port.memory(
      load: fn(books, c: InvoiceCommand) {
        let standing = case c {
          Issue(..) -> Some(standing(books, c.account))
          Cancel(..) -> None
        }
        #(invoice(books, c.account, c.invoice), standing)
      },
      save: fn(books, s: Step(InvoiceCommand, Option(Invoice), Invoice)) {
        put_invoice(books, s.command.account, s.command.invoice, s.change)
      },
    ),
    payment: port.memory(
      load: fn(books: Books, c: Pay) {
        let recorded = case dict.get(books, c.account) {
          Ok(book) -> dict.has_key(book.payments, c.payment)
          Error(Nil) -> False
        }
        #(
          Paying(
            standing(books, c.account).account,
            invoice(books, c.account, c.invoice),
            recorded,
          ),
          Nil,
        )
      },
      save: fn(books, s: Step(Pay, Paying, Settlement)) {
        books
        |> put_account(s.command.account, s.change.account)
        |> put_invoice(s.command.account, s.command.invoice, s.change.invoice)
        |> amend(s.command.account, fn(book) {
          let payments =
            dict.insert(book.payments, s.command.payment, s.change.payment)
          Book(..book, payments:)
        })
      },
    ),
    collection: port.memory(
      load: fn(books, c: Collect) {
        #(invoice(books, c.account, c.invoice), Nil)
      },
      save: fn(books, s: Step(Collect, Option(Invoice), Invoice)) {
        put_invoice(books, s.command.account, s.command.invoice, s.change)
      },
    ),
    reopen: reopen(fn(books, c) {
      #(invoice(books, c.account, c.invoice), standing(books, c.account))
    }),
    closing: port.memory(
      load: fn(books, c: Close) {
        let standing = standing(books, c.account)
        #(standing.account, standing.open)
      },
      save: fn(books, s: Step(Close, Option(Account), Nil)) {
        dict.delete(books, s.command.account)
      },
    ),
  )
}

/// The `reopen` port over another load and over books that nothing keeps, which
/// only a test needs.
pub fn reopen(
  load: fn(Books, Reopen) -> #(Option(Invoice), Standing),
) -> Port(Memory(Books), Reopen, Option(Invoice), Standing, Invoice) {
  port.memory(load:, save: fn(books, s: Step(Reopen, Option(Invoice), Invoice)) {
    put_invoice(books, s.command.account, s.command.invoice, s.change)
  })
}

/// The read behind the credit limit.
pub fn standing(books: Books, account: String) -> Standing {
  case dict.get(books, account) {
    Ok(book) -> Standing(Some(book.account), policy.open_total(book))
    Error(Nil) -> Standing(None, 0)
  }
}

pub fn invoice(books: Books, account: String, id: String) -> Option(Invoice) {
  case dict.get(books, account) {
    Ok(book) -> dict.get(book.invoices, id) |> option.from_result
    Error(Nil) -> None
  }
}

fn put_account(books: Books, id: String, account: Account) -> Books {
  let book = case dict.get(books, id) {
    Ok(book) -> Book(..book, account:)
    Error(Nil) -> Book(account, dict.new(), dict.new())
  }
  dict.insert(books, id, book)
}

pub fn put_invoice(
  books: Books,
  account: String,
  id: String,
  invoice: Invoice,
) -> Books {
  use book <- amend(books, account)
  Book(..book, invoices: dict.insert(book.invoices, id, invoice))
}

/// Only an open account has invoices and payments. A write to another is
/// lost, which `runtime.checked` finds.
fn amend(books: Books, account: String, change: fn(Book) -> Book) -> Books {
  case dict.get(books, account) {
    Ok(book) -> dict.insert(books, account, change(book))
    Error(Nil) -> books
  }
}
