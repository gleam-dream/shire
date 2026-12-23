//// This module contains the code to run the sql queries defined in
//// `./src/billing/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import gleam/option.{type Option}
import gleam/time/timestamp.{type Timestamp}
import pog

/// Runs the `add_line` query
/// defined in `./src/billing/sql/add_line.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn add_line(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: Int,
  arg_4: Int,
  arg_5: String,
  arg_6: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO billing.lines (household, month, number, version, tariff, cents)
VALUES ($1, $2, $3, $4, $5, $6)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `add_payment` query
/// defined in `./src/billing/sql/add_payment.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn add_payment(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: Int,
  arg_4: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO billing.payments (reference, household, month, cents) VALUES ($1, $2, $3, $4)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `add_period` query
/// defined in `./src/billing/sql/add_period.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn add_period(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: String,
  arg_4: Int,
  arg_5: Int,
  arg_6: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO billing.periods (household, from_month, tariff, day_price, night_price, monthly_fee)
VALUES ($1, $2, $3, $4, $5, $6)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `bill` query
/// defined in `./src/billing/sql/bill.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type BillRow {
  BillRow(
    day_kwh: Int,
    night_kwh: Int,
    version: Int,
    stage: BillStage,
    due_at: Option(Timestamp),
    paid: Int,
  )
}

/// Runs the `bill` query
/// defined in `./src/billing/sql/bill.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn bill(
  db: pog.Connection,
  household: String,
  month: Int,
) -> Result(pog.Returned(BillRow), pog.QueryError) {
  let decoder = {
    use day_kwh <- decode.field(0, decode.int)
    use night_kwh <- decode.field(1, decode.int)
    use version <- decode.field(2, decode.int)
    use stage <- decode.field(3, bill_stage_decoder())
    use due_at <- decode.field(4, decode.optional(pog.timestamp_decoder()))
    use paid <- decode.field(5, decode.int)
    decode.success(BillRow(
      day_kwh:,
      night_kwh:,
      version:,
      stage:,
      due_at:,
      paid:,
    ))
  }

  "SELECT day_kwh, night_kwh, version, stage, due_at,
  (SELECT coalesce(sum(cents), 0) FROM billing.payments p
    WHERE p.household = b.household AND p.month = b.month)::bigint AS paid
FROM billing.bills b WHERE household = $1 AND month = $2
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.int(month))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `forget` query
/// defined in `./src/billing/sql/forget.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn forget(
  db: pog.Connection,
  household: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "WITH
  tariffs AS (DELETE FROM billing.periods WHERE household = $1),
  paid AS (DELETE FROM billing.payments WHERE household = $1),
  priced AS (DELETE FROM billing.lines WHERE household = $1)
DELETE FROM billing.bills WHERE household = $1
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `kept` query
/// defined in `./src/billing/sql/kept.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type KeptRow {
  KeptRow(is_known: Bool, bills: Int)
}

/// Whether the household has a tariff or a bill, and how many bills.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn kept(
  db: pog.Connection,
  household: String,
) -> Result(pog.Returned(KeptRow), pog.QueryError) {
  let decoder = {
    use is_known <- decode.field(0, decode.bool)
    use bills <- decode.field(1, decode.int)
    decode.success(KeptRow(is_known:, bills:))
  }

  "-- Whether the household has a tariff or a bill, and how many bills.
SELECT
  EXISTS (SELECT FROM billing.periods WHERE household = $1) OR count(*) > 0 AS \"is_known!\",
  count(*)::integer AS \"bills!\"
FROM billing.bills WHERE household = $1
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `lines` query
/// defined in `./src/billing/sql/lines.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type LinesRow {
  LinesRow(version: Int, tariff: String, cents: Int)
}

/// Runs the `lines` query
/// defined in `./src/billing/sql/lines.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn lines(
  db: pog.Connection,
  household: String,
  month: Int,
) -> Result(pog.Returned(LinesRow), pog.QueryError) {
  let decoder = {
    use version <- decode.field(0, decode.int)
    use tariff <- decode.field(1, decode.string)
    use cents <- decode.field(2, decode.int)
    decode.success(LinesRow(version:, tariff:, cents:))
  }

  "SELECT version, tariff, cents
FROM billing.lines WHERE household = $1 AND month = $2 ORDER BY number
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.int(month))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `months` query
/// defined in `./src/billing/sql/months.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type MonthsRow {
  MonthsRow(month: Int)
}

/// Runs the `months` query
/// defined in `./src/billing/sql/months.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn months(
  db: pog.Connection,
  household: String,
  arg_2: Int,
) -> Result(pog.Returned(MonthsRow), pog.QueryError) {
  let decoder = {
    use month <- decode.field(0, decode.int)
    decode.success(MonthsRow(month:))
  }

  "SELECT month FROM billing.bills WHERE household = $1 AND month >= $2 ORDER BY month
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `overdue` query
/// defined in `./src/billing/sql/overdue.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type OverdueRow {
  OverdueRow(household: String, month: Int, due_at: Option(Timestamp))
}

/// A page of what `payment_overdue` said and still holds.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn overdue(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: Int,
) -> Result(pog.Returned(OverdueRow), pog.QueryError) {
  let decoder = {
    use household <- decode.field(0, decode.string)
    use month <- decode.field(1, decode.int)
    use due_at <- decode.field(2, decode.optional(pog.timestamp_decoder()))
    decode.success(OverdueRow(household:, month:, due_at:))
  }

  "-- A page of what `payment_overdue` said and still holds.
SELECT household, month, due_at FROM billing.bills
WHERE stage = 'overdue' AND (household, month) > ($1, $2)
ORDER BY household, month LIMIT $3
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `past_due` query
/// defined in `./src/billing/sql/past_due.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type PastDueRow {
  PastDueRow(cents: Int)
}

/// What is past due of all bills. A paid one can have a credit.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn past_due(
  db: pog.Connection,
  household: String,
) -> Result(pog.Returned(PastDueRow), pog.QueryError) {
  let decoder = {
    use cents <- decode.field(0, decode.int)
    decode.success(PastDueRow(cents:))
  }

  "-- What is past due of all bills. A paid one can have a credit.
WITH counted AS (
  SELECT month FROM billing.bills
  WHERE household = $1 AND stage IN ('overdue', 'paid')
)
SELECT (
  (SELECT coalesce(sum(cents), 0) FROM billing.lines
    WHERE household = $1 AND month IN (SELECT month FROM counted))
  - (SELECT coalesce(sum(cents), 0) FROM billing.payments
    WHERE household = $1 AND month IN (SELECT month FROM counted))
)::bigint AS cents
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `period` query
/// defined in `./src/billing/sql/period.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type PeriodRow {
  PeriodRow(tariff: String, day_price: Int, night_price: Int, monthly_fee: Int)
}

/// Runs the `period` query
/// defined in `./src/billing/sql/period.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn period(
  db: pog.Connection,
  household: String,
  from_month: Int,
) -> Result(pog.Returned(PeriodRow), pog.QueryError) {
  let decoder = {
    use tariff <- decode.field(0, decode.string)
    use day_price <- decode.field(1, decode.int)
    use night_price <- decode.field(2, decode.int)
    use monthly_fee <- decode.field(3, decode.int)
    decode.success(PeriodRow(tariff:, day_price:, night_price:, monthly_fee:))
  }

  "SELECT tariff, day_price, night_price, monthly_fee
FROM billing.periods WHERE household = $1 AND from_month = $2
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.int(from_month))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// The last parameter holds one due time or none: Squirrel has no nullable
/// parameter.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_bill(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: Int,
  arg_4: Int,
  arg_5: Int,
  arg_6: BillStage,
  arg_7: List(Timestamp),
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- The last parameter holds one due time or none: Squirrel has no nullable
-- parameter.
INSERT INTO billing.bills (household, month, day_kwh, night_kwh, version, stage, due_at)
VALUES ($1, $2, $3, $4, $5, $6, ($7::timestamp[])[1])
ON CONFLICT (household, month) DO UPDATE
SET day_kwh = excluded.day_kwh, night_kwh = excluded.night_kwh,
  version = excluded.version, stage = excluded.stage, due_at = excluded.due_at
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.parameter(bill_stage_encoder(arg_6))
  |> pog.parameter(pog.array(fn(value) { pog.timestamp(value) }, arg_7))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `tariff` query
/// defined in `./src/billing/sql/tariff.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type TariffRow {
  TariffRow(tariff: String, day_price: Int, night_price: Int, monthly_fee: Int)
}

/// Runs the `tariff` query
/// defined in `./src/billing/sql/tariff.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn tariff(
  db: pog.Connection,
  household: String,
  arg_2: Int,
) -> Result(pog.Returned(TariffRow), pog.QueryError) {
  let decoder = {
    use tariff <- decode.field(0, decode.string)
    use day_price <- decode.field(1, decode.int)
    use night_price <- decode.field(2, decode.int)
    use monthly_fee <- decode.field(3, decode.int)
    decode.success(TariffRow(tariff:, day_price:, night_price:, monthly_fee:))
  }

  "SELECT tariff, day_price, night_price, monthly_fee
FROM billing.periods WHERE household = $1 AND from_month <= $2
ORDER BY from_month DESC LIMIT 1
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

// --- Enums -------------------------------------------------------------------

/// Corresponds to the Postgres `bill_stage` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type BillStage {
  Paid
  Disputed
  Overdue
  Issued
  Waiting
}

fn bill_stage_decoder() -> decode.Decoder(BillStage) {
  use bill_stage <- decode.then(decode.string)
  case bill_stage {
    "paid" -> decode.success(Paid)
    "disputed" -> decode.success(Disputed)
    "overdue" -> decode.success(Overdue)
    "issued" -> decode.success(Issued)
    "waiting" -> decode.success(Waiting)
    _ -> decode.failure(Paid, "BillStage")
  }
}

fn bill_stage_encoder(bill_stage) -> pog.Value {
  case bill_stage {
    Paid -> "paid"
    Disputed -> "disputed"
    Overdue -> "overdue"
    Issued -> "issued"
    Waiting -> "waiting"
  }
  |> pog.text
}
