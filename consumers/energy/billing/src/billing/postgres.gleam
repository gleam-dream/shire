//// The ports on PostgreSQL, and what the application reads outside a turn.

import billing.{type Ports, Ports}
import billing/account.{type AskDebt, type Started, type TariffStarted}
import billing/bill.{
  type Bill, type PaymentOverdue, Billed, Disputed, Issued, Line, Overdue, Paid,
  PaymentOverdue, Waiting,
}
import billing/price.{type Tariff, Tariff, Use}
import billing/sql
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import shire/error.{type Fault}
import shire/port.{
  type Db, type Failure, type Postgres, type Reading, type Step, type Writing,
}
import shire/runtime.{type Store}

pub fn ports() -> Ports(Postgres) {
  Ports(
    account: port.postgres(
      load: fn(db, c: TariffStarted) {
        use row <- result.try(
          port.optional(db, sql.period(_, c.household, c.month)),
        )
        let started = {
          use r <- option.map(row)
          Tariff(r.tariff, r.day_price, r.night_price, r.monthly_fee)
        }
        use billed <- result.map(months(db, c.household, c.month))
        #(started, billed)
      },
      save: fn(db, s: Step(TariffStarted, Option(Tariff), Started)) {
        let Tariff(name, day, night, fee) = s.change.tariff
        let #(household, month) = #(s.command.household, s.command.month)
        port.wrote(
          db,
          sql.add_period(_, household, month, name, day, night, fee),
          rows: 1,
        )
      },
    ),
    debt: port.postgres(
      load: fn(db, c: AskDebt) {
        use past_due <- result.map(port.one(db, sql.past_due(_, c.household)))
        #(Nil, past_due.cents)
      },
      save: fn(_, _) { Ok(Nil) },
    ),
    bill: port.postgres(load: load_bill, save: save_bill),
    closing: port.postgres(
      load: fn(db, household) {
        use found <- result.map(port.one(db, sql.kept(_, household)))
        #(found.is_known, found.bills)
      },
      save: fn(db, s) {
        port.wrote(db, sql.forget(_, s.command), rows: s.change)
      },
    ),
  )
}

pub fn load_bill(
  db: Db(Reading),
  c: bill.Command,
) -> Result(#(Option(Bill), Option(Tariff)), Failure) {
  use bill <- result.try(bill(db, c.household, c.month))
  use row <- result.map(port.optional(db, sql.tariff(_, c.household, c.month)))
  let tariff = {
    use r <- option.map(row)
    Tariff(r.tariff, r.day_price, r.night_price, r.monthly_fee)
  }
  #(bill, tariff)
}

/// The bill, then the lines that are new, and the payment.
pub fn save_bill(
  db: Db(Writing),
  s: Step(bill.Command, Option(Bill), Bill),
) -> Result(Nil, Failure) {
  let #(household, month) = #(s.command.household, s.command.month)
  let Use(day, night, version) = s.change.used
  let #(stage, due) = case s.change {
    Waiting(_) -> #(sql.Waiting, [])
    Billed(stage: Issued(due), ..) -> #(sql.Issued, [due])
    Billed(stage: Overdue(due), ..) -> #(sql.Overdue, [due])
    Billed(stage: Disputed, ..) -> #(sql.Disputed, [])
    Billed(stage: Paid, ..) -> #(sql.Paid, [])
  }
  use _ <- result.try(port.wrote(
    db,
    sql.put_bill(_, household, month, day, night, version, stage, due),
    rows: 1,
  ))
  let old = list.length(option.map(s.before, bill.lines) |> option.unwrap([]))
  let new =
    bill.lines(s.change)
    |> list.index_map(fn(line, i) { #(i + 1, line) })
    |> list.drop(old)
  use _ <- result.try(
    port.each(
      db,
      new,
      key: fn(line) { int.to_string(line.0) },
      query: fn(db, line) {
        let #(number, Line(version, tariff, cents)) = line
        sql.add_line(db, household, month, number, version, tariff, cents)
      },
    ),
  )
  case s.command {
    bill.Pay(reference:, cents:, ..) ->
      port.wrote(
        db,
        sql.add_payment(_, reference, household, month, cents),
        rows: 1,
      )
    _ -> Ok(Nil)
  }
}

pub fn bill(
  db: Db(access),
  household: String,
  month: Int,
) -> Result(Option(Bill), Failure) {
  use row <- result.try(port.optional(db, sql.bill(_, household, month)))
  use rows <- result.try(port.rows(db, sql.lines(_, household, month)))
  case row {
    None -> Ok(None)
    Some(row) -> {
      let used = Use(row.day_kwh, row.night_kwh, row.version)
      let lines = list.map(rows, fn(r) { Line(r.version, r.tariff, r.cents) })
      let billed = fn(stage) {
        Ok(Some(Billed(used:, lines:, paid: row.paid, stage:)))
      }
      case row.stage, row.due_at {
        sql.Waiting, _ -> Ok(Some(Waiting(used)))
        sql.Issued, Some(due) -> billed(Issued(due))
        sql.Overdue, Some(due) -> billed(Overdue(due))
        sql.Disputed, _ -> billed(Disputed)
        sql.Paid, _ -> billed(Paid)
        sql.Issued, None | sql.Overdue, None ->
          Error(port.unexpected("an open bill without a due time"))
      }
    }
  }
}

/// Whether the household has a tariff or a bill.
pub fn is_known(db: Db(access), household: String) -> Result(Bool, Failure) {
  use found <- result.map(port.one(db, sql.kept(_, household)))
  found.is_known
}

fn months(
  db: Db(access),
  household: String,
  from: Int,
) -> Result(List(Int), Failure) {
  use rows <- result.map(port.rows(db, sql.months(_, household, from)))
  list.map(rows, fn(row) { row.month })
}

/// A household's bills by month.
pub fn bills(
  store: Store(Postgres),
  household: String,
) -> Result(List(#(Int, Bill)), Fault) {
  use db <- runtime.read(store)
  use months <- result.try(months(db, household, 0))
  use found <- result.map(
    list.try_map(months, fn(month) {
      use bill <- result.map(bill(db, household, month))
      option.map(bill, fn(bill) { #(month, bill) })
    }),
  )
  option.values(found)
}

/// The bills that are overdue, as `payment_overdue` has said it: a page for
/// `event.import_past`.
pub fn overdue(
  db: Db(Reading),
  after: Option(PaymentOverdue),
) -> Result(List(PaymentOverdue), Failure) {
  let #(household, month) = case after {
    Some(last) -> #(last.household, last.month)
    None -> #("", -1)
  }
  use rows <- result.map(port.rows(db, sql.overdue(_, household, month, 100)))
  use row <- list.filter_map(rows)
  option.map(row.due_at, PaymentOverdue(row.household, row.month, _))
  |> option.to_result(Nil)
}
