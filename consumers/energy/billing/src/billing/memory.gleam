//// The ports in memory, for tests and for a simulation of what months would
//// cost.

import billing.{type Ports, Ports}
import billing/account.{type AskDebt, type Started, type TariffStarted}
import billing/bill.{type Bill}
import billing/price.{type Tariff}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option}
import shire/port.{type Memory, type Step}

/// The tariffs by household and first month, the bills by household and month,
/// and the bank's references with the household that paid.
pub type Books {
  Books(
    periods: Dict(#(String, Int), Tariff),
    bills: Dict(#(String, Int), Bill),
    references: List(#(String, String)),
  )
}

pub fn no_books() -> Books {
  Books(periods: dict.new(), bills: dict.new(), references: [])
}

pub fn ports() -> Ports(Memory(Books)) {
  Ports(
    account: port.memory(
      load: fn(books: Books, c: TariffStarted) {
        let started = dict.get(books.periods, #(c.household, c.month))
        let billed =
          list.filter(months(books.bills, c.household), fn(month) {
            month >= c.month
          })
        #(option.from_result(started), billed)
      },
      save: fn(books, s: Step(TariffStarted, Option(Tariff), Started)) {
        let key = #(s.command.household, s.command.month)
        Books(
          ..books,
          periods: dict.insert(books.periods, key, s.change.tariff),
        )
      },
    ),
    debt: port.memory(
      load: fn(books: Books, c: AskDebt) {
        let theirs =
          dict.filter(books.bills, fn(key, _) { key.0 == c.household })
        #(Nil, int.sum(list.map(dict.values(theirs), bill.past_due)))
      },
      save: fn(books, _) { books },
    ),
    bill: port.memory(
      load: fn(books: Books, c: bill.Command) {
        let bill = dict.get(books.bills, #(c.household, c.month))
        #(option.from_result(bill), tariff(books, c.household, c.month))
      },
      save: fn(books, s) {
        let key = #(s.command.household, s.command.month)
        let references = case s.command {
          bill.Pay(reference:, household:, ..) -> [
            #(reference, household),
            ..books.references
          ]
          _ -> books.references
        }
        let bills = dict.insert(books.bills, key, s.change)
        Books(..books, bills:, references:)
      },
    )
      |> port.constrained(by: fn(books: Books) {
        let references = list.map(books.references, fn(paid) { paid.0 })
        case list.unique(references) == references {
          True -> Ok(Nil)
          False -> Error("payments_reference_once")
        }
      }),
    closing: port.memory(
      load: fn(books: Books, household) {
        let bills = list.length(months(books.bills, household))
        #(bills > 0 || months(books.periods, household) != [], bills)
      },
      save: fn(books, s) {
        Books(
          periods: without(books.periods, s.command),
          bills: without(books.bills, s.command),
          references: list.filter(books.references, fn(paid) {
            paid.1 != s.command
          }),
        )
      },
    ),
  )
}

/// The last one that has started by this month.
pub fn tariff(books: Books, household: String, month: Int) -> Option(Tariff) {
  months(books.periods, household)
  |> list.filter(fn(from) { from <= month })
  |> list.last
  |> option.from_result
  |> option.then(fn(from) {
    option.from_result(dict.get(books.periods, #(household, from)))
  })
}

fn without(
  all: Dict(#(String, Int), a),
  household: String,
) -> Dict(#(String, Int), a) {
  dict.filter(all, fn(key, _) { key.0 != household })
}

/// A household's months, in order.
fn months(of: Dict(#(String, Int), a), household: String) -> List(Int) {
  dict.keys(of)
  |> list.filter(fn(key) { key.0 == household })
  |> list.map(fn(key) { key.1 })
  |> list.sort(int.compare)
}
