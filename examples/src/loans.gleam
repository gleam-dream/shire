//// A library lends books: the first example of the README. A member must
//// exist, and a loan becomes late at its due time.

import folio/codec
import folio/context
import folio/port.{
  type Db, type Failure, type Memory, type Port, type Postgres, type Reading,
  type Step, type Writing,
}
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/option.{type Option, None, Some}
import gleam/order.{Eq, Gt, Lt}
import gleam/result
import gleam/set.{type Set}
import gleam/time/timestamp.{type Timestamp}
import loans/sql

pub type Command {
  Lend(book: String, member: String, due: Timestamp)
  Return(book: String)
  /// Only the deadline sends it: nobody else can make a `Clock`.
  Overdue(book: String, by: Clock)
}

pub opaque type Clock {
  Clock
}

pub type Loan {
  Loan(member: String, due: Timestamp, late: Bool)
}

/// The fact: what a new loan must know about its member.
pub type Member {
  Unread
  Unknown
  Known
}

/// The state is the loan, or `None` while the book is in. A change is the loan
/// it becomes.
pub type LoanPort(mode) =
  Port(mode, Command, Option(Loan), Member, Option(Loan))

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
      command: codec.initial("loan", command()),
      key: fn(c) { c.book },
      answer: codec.initial("loan answer", codec.unit),
      refusal: codec.initial("loan refusal", codec.text),
    )
  let #(ctx, end) = workflow.deadline(ctx, "due", of: loan, to: loan)
  let lending =
    workflow.define(
      loan,
      port,
      decide: fn(loan, member, command, now) {
        case command, loan, member {
          Lend(member:, due:, ..), None, Known ->
            case timestamp.compare(due, now) {
              Gt -> Accept(Nil, Some(Loan(member, due, late: False)))
              Lt | Eq -> Refuse("due in the past")
            }
          Lend(..), None, _ -> Refuse("unknown member")
          Lend(..), Some(_), _ -> Refuse("already lent")
          Return(_), Some(_), _ -> Accept(Nil, None)
          Overdue(..), Some(loan), _ ->
            Accept(Nil, Some(Loan(..loan, late: True)))
          Return(_), None, _ | Overdue(..), None, _ -> Refuse("not lent")
        }
      },
      evolve: fn(_, next) { next },
      react: fn(step, _now) {
        case step.after {
          Some(Loan(late: True, ..)) -> []
          Some(Loan(due:, ..)) -> [
            workflow.arm(end, Overdue(step.command.book, Clock), due:),
          ]
          None -> [workflow.disarm(end)]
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
      codec.pair(codec.text, codec.pair(codec.text, codec.timestamp)),
      fn(c) { Lend(c.0, c.1.0, c.1.1) },
    )
  let return = codec.variant("return", codec.text, Return)
  let overdue = codec.variant("overdue", codec.text, Overdue(_, Clock))
  codec.variants(
    [codec.case_of(lend), codec.case_of(return), codec.case_of(overdue)],
    fn(c) {
      case c {
        Lend(book, member, due) -> codec.tag(lend, #(book, #(member, due)))
        Return(book) -> codec.tag(return, book)
        Overdue(book, _) -> codec.tag(overdue, book)
      }
    },
  )
}

pub fn postgres() -> LoanPort(Postgres) {
  port.postgres(load:, save:)
}

fn load(
  db: Db(Reading),
  c: Command,
) -> Result(#(Option(Loan), Member), Failure) {
  use row <- result.try(port.optional(db, sql.loan(_, c.book)))
  let loan = option.map(row, fn(r) { Loan(r.member, r.due, r.late) })
  case c {
    Lend(member:, ..) -> {
      use member <- result.map(port.one(db, sql.member_exists(_, member)))
      case member.found {
        True -> #(loan, Known)
        False -> #(loan, Unknown)
      }
    }
    Return(_) | Overdue(..) -> Ok(#(loan, Unread))
  }
}

fn save(
  db: Db(Writing),
  s: Step(Command, Option(Loan), Option(Loan)),
) -> Result(Nil, Failure) {
  case s.after {
    Some(Loan(member, due, late)) ->
      port.wrote(
        db,
        sql.put_loan(_, s.command.book, member, due, late),
        rows: 1,
      )
    None -> port.wrote(db, sql.remove_loan(_, s.command.book), rows: 1)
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
        Return(_) | Overdue(..) -> Unread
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
