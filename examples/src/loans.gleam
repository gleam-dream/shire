//// A library lends books: the first example of the README. A member must
//// exist, and a loan becomes late at its due time.

import folio/codec
import folio/context
import folio/port.{
  type Failure, type Memory, type Port, type Postgres, type Step,
}
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import loans/sql
import pog

pub type Command {
  Lend(book: String, member: String, due: Int)
  Return(book: String)
  Overdue(book: String)
}

pub type Loan {
  Loan(member: String, due: Int, late: Bool)
}

/// The fact: what a new loan must know about its member.
pub type Member {
  Unread
  Unknown
  Known
}

/// `react` sees no command, so the change names the book.
pub type Change {
  Change(book: String, loan: Option(Loan))
}

pub type LoanPort(mode) =
  Port(mode, Command, Option(Loan), Member, Change)

pub type Loans(mode) {
  Loans(
    definition: context.Definition(mode),
    loan: Address(Command, Nil, String),
  )
}

pub fn new(port: LoanPort(mode)) -> Result(Loans(mode), context.Problem) {
  let ctx = context.rooted("loans", codec.text) |> context.revision(1)
  let #(ctx, loan) =
    workflow.at(
      ctx,
      "loan",
      key: fn(c: Command) { c.book },
      command: codec.initial("loan", command()),
      answer: codec.initial("loan answer", codec.unit),
      refusal: codec.initial("loan refusal", codec.text),
    )
  let lending =
    workflow.define(
      loan,
      port,
      decide: fn(loan, member, command, now) {
        case command, loan, member {
          Lend(due:, ..), None, Known if due <= now -> Refuse("due in the past")
          Lend(book, member, due), None, Known ->
            Accept(Nil, Change(book, Some(Loan(member, due, late: False))))
          Lend(..), None, _ -> Refuse("unknown member")
          Lend(..), Some(_), _ -> Refuse("already lent")
          Return(book), Some(_), _ -> Accept(Nil, Change(book, None))
          Overdue(book), Some(loan), _ ->
            Accept(Nil, Change(book, Some(Loan(..loan, late: True))))
          Return(_), None, _ | Overdue(_), None, _ -> Refuse("not lent")
        }
      },
      evolve: fn(_, change: Change) { change.loan },
      react: fn(after, change: Change, _now) {
        case after {
          Some(Loan(late: True, ..)) -> []
          Some(Loan(due:, ..)) -> [
            workflow.arm(loan, Overdue(change.book), slot: "due", due:),
          ]
          None -> [workflow.disarm("due")]
        }
      },
    )
  use definition <- result.map(
    ctx |> context.workflow(lending) |> context.build,
  )
  Loans(definition, loan)
}

fn command() -> codec.Codec(Command) {
  let lend =
    codec.variant(
      "lend",
      codec.pair(codec.text, codec.pair(codec.text, codec.integer)),
      fn(c) { Lend(c.0, c.1.0, c.1.1) },
    )
  let return = codec.variant("return", codec.text, Return)
  let overdue = codec.variant("overdue", codec.text, Overdue)
  codec.variants(
    [codec.case_of(lend), codec.case_of(return), codec.case_of(overdue)],
    fn(c) {
      case c {
        Lend(book, member, due) -> codec.tag(lend, #(book, #(member, due)))
        Return(book) -> codec.tag(return, book)
        Overdue(book) -> codec.tag(overdue, book)
      }
    },
  )
}

pub fn postgres() -> LoanPort(Postgres) {
  port.postgres(load:, save:)
}

fn load(
  db: pog.Connection,
  c: Command,
) -> Result(#(Option(Loan), Member), Failure) {
  use row <- result.try(port.optional(sql.loan(db, c.book)))
  let loan = option.map(row, fn(r) { Loan(r.member, r.due, r.late) })
  case c {
    Lend(member:, ..) -> {
      use member <- result.map(port.one(sql.member_exists(db, member)))
      case member.found {
        True -> #(loan, Known)
        False -> #(loan, Unknown)
      }
    }
    Return(_) | Overdue(_) -> Ok(#(loan, Unread))
  }
}

fn save(
  db: pog.Connection,
  s: Step(Command, Option(Loan), Change),
) -> Result(Nil, Failure) {
  case s.after {
    Some(Loan(member, due, late)) -> {
      use due <- result.try(port.bigint(due))
      port.wrote(sql.put_loan(db, s.command.book, member, due, late), rows: 1)
    }
    None -> port.wrote(sql.remove_loan(db, s.command.book), rows: 1)
  }
}

pub type Shelves {
  Shelves(members: Set(String), loans: Dict(String, Loan))
}

pub fn memory() -> LoanPort(Memory(Shelves)) {
  port.memory(
    load: fn(db: Shelves, c: Command) {
      let member = case c {
        Lend(member:, ..) ->
          case set.contains(db.members, member) {
            True -> Known
            False -> Unknown
          }
        Return(_) | Overdue(_) -> Unread
      }
      #(dict.get(db.loans, c.book) |> option.from_result, member)
    },
    save: fn(db, s) {
      let loans = case s.after {
        Some(loan) -> dict.insert(db.loans, s.command.book, loan)
        None -> dict.delete(db.loans, s.command.book)
      }
      Shelves(..db, loans:)
    },
  )
}
