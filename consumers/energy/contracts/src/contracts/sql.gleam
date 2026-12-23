//// This module contains the code to run the sql queries defined in
//// `./src/contracts/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import gleam/option.{type Option}
import pog

/// Runs the `add_offer` query
/// defined in `./src/contracts/sql/add_offer.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn add_offer(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: Int,
  arg_5: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO contracts.offers (household, offer, tariff, present, offered, standing)
VALUES ($1, $2, $3, $4, $5, 'saved')
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `add_offer_month` query
/// defined in `./src/contracts/sql/add_offer_month.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn add_offer_month(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: Int,
  arg_4: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO contracts.offer_months (household, offer, month, version) VALUES ($1, $2, $3, $4)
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
/// defined in `./src/contracts/sql/add_period.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn add_period(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO contracts.periods (household, month, tariff) VALUES ($1, $2, $3)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `corrected` query
/// defined in `./src/contracts/sql/corrected.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CorrectedRow {
  CorrectedRow(month: Int)
}

/// Runs the `corrected` query
/// defined in `./src/contracts/sql/corrected.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn corrected(
  db: pog.Connection,
  u_household: String,
  arg_2: List(Int),
  arg_3: List(Int),
) -> Result(pog.Returned(CorrectedRow), pog.QueryError) {
  let decoder = {
    use month <- decode.field(0, decode.int)
    decode.success(CorrectedRow(month:))
  }

  "SELECT u.month
FROM contracts.uses u
JOIN unnest($2::integer[], $3::integer[]) AS used (month, version) USING (month)
WHERE u.household = $1 AND u.version > used.version
ORDER BY u.month
"
  |> pog.query
  |> pog.parameter(pog.text(u_household))
  |> pog.parameter(pog.array(fn(value) { pog.int(value) }, arg_2))
  |> pog.parameter(pog.array(fn(value) { pog.int(value) }, arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Squirrel gives a parameter no null, so the switch is an array of one or none.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn end_offer(
  db: pog.Connection,
  household: String,
  offer: String,
  arg_3: String,
  arg_4: List(Int),
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Squirrel gives a parameter no null, so the switch is an array of one or none.
UPDATE contracts.offers SET standing = $3, switch = ($4::integer[])[1]
WHERE household = $1 AND offer = $2
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.text(offer))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.array(fn(value) { pog.int(value) }, arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `forget` query
/// defined in `./src/contracts/sql/forget.sql`.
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
  tariffs AS (DELETE FROM contracts.periods WHERE household = $1),
  versions AS (DELETE FROM contracts.uses WHERE household = $1),
  latest AS (DELETE FROM contracts.switches WHERE household = $1),
  months AS (DELETE FROM contracts.offer_months WHERE household = $1)
DELETE FROM contracts.offers WHERE household = $1
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `kept` query
/// defined in `./src/contracts/sql/kept.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type KeptRow {
  KeptRow(is_known: Bool, offers: Int)
}

/// Whether the household has any row, and how many offers.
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
    use offers <- decode.field(1, decode.int)
    decode.success(KeptRow(is_known:, offers:))
  }

  "-- Whether the household has any row, and how many offers.
SELECT
  EXISTS (SELECT FROM contracts.periods WHERE household = $1)
    OR EXISTS (SELECT FROM contracts.uses WHERE household = $1)
    OR count(*) > 0 AS \"is_known!\",
  count(*)::integer AS \"offers!\"
FROM contracts.offers WHERE household = $1
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `latest_period` query
/// defined in `./src/contracts/sql/latest_period.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type LatestPeriodRow {
  LatestPeriodRow(month: Int, tariff: String)
}

/// Runs the `latest_period` query
/// defined in `./src/contracts/sql/latest_period.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn latest_period(
  db: pog.Connection,
  household: String,
) -> Result(pog.Returned(LatestPeriodRow), pog.QueryError) {
  let decoder = {
    use month <- decode.field(0, decode.int)
    use tariff <- decode.field(1, decode.string)
    decode.success(LatestPeriodRow(month:, tariff:))
  }

  "SELECT month, tariff FROM contracts.periods WHERE household = $1 ORDER BY month DESC LIMIT 1
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `offer` query
/// defined in `./src/contracts/sql/offer.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type OfferRow {
  OfferRow(
    tariff: String,
    present: Int,
    offered: Int,
    standing: String,
    switch: Option(Int),
  )
}

/// Runs the `offer` query
/// defined in `./src/contracts/sql/offer.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn offer(
  db: pog.Connection,
  household: String,
  offer: String,
) -> Result(pog.Returned(OfferRow), pog.QueryError) {
  let decoder = {
    use tariff <- decode.field(0, decode.string)
    use present <- decode.field(1, decode.int)
    use offered <- decode.field(2, decode.int)
    use standing <- decode.field(3, decode.string)
    use switch <- decode.field(4, decode.optional(decode.int))
    decode.success(OfferRow(tariff:, present:, offered:, standing:, switch:))
  }

  "SELECT tariff, present, offered, standing, switch FROM contracts.offers WHERE household = $1 AND offer = $2
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.text(offer))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `offer_months` query
/// defined in `./src/contracts/sql/offer_months.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type OfferMonthsRow {
  OfferMonthsRow(month: Int, version: Int)
}

/// Runs the `offer_months` query
/// defined in `./src/contracts/sql/offer_months.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn offer_months(
  db: pog.Connection,
  household: String,
  offer: String,
) -> Result(pog.Returned(OfferMonthsRow), pog.QueryError) {
  let decoder = {
    use month <- decode.field(0, decode.int)
    use version <- decode.field(1, decode.int)
    decode.success(OfferMonthsRow(month:, version:))
  }

  "SELECT month, version FROM contracts.offer_months WHERE household = $1 AND offer = $2 ORDER BY month
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.text(offer))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `open_switches` query
/// defined in `./src/contracts/sql/open_switches.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type OpenSwitchesRow {
  OpenSwitchesRow(
    household: String,
    number: Int,
    stage: String,
    cents: Option(Int),
    overdue: Option(Int),
    starts: Option(Int),
  )
}

/// Runs the `open_switches` query
/// defined in `./src/contracts/sql/open_switches.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn open_switches(
  db: pog.Connection,
) -> Result(pog.Returned(OpenSwitchesRow), pog.QueryError) {
  let decoder = {
    use household <- decode.field(0, decode.string)
    use number <- decode.field(1, decode.int)
    use stage <- decode.field(2, decode.string)
    use cents <- decode.field(3, decode.optional(decode.int))
    use overdue <- decode.field(4, decode.optional(decode.int))
    use starts <- decode.field(5, decode.optional(decode.int))
    decode.success(OpenSwitchesRow(
      household:,
      number:,
      stage:,
      cents:,
      overdue:,
      starts:,
    ))
  }

  "SELECT household, number, stage, cents, overdue, starts FROM contracts.switches
WHERE open
ORDER BY household COLLATE \"C\"
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `periods` query
/// defined in `./src/contracts/sql/periods.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type PeriodsRow {
  PeriodsRow(month: Int, tariff: String)
}

/// Runs the `periods` query
/// defined in `./src/contracts/sql/periods.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn periods(
  db: pog.Connection,
  household: String,
) -> Result(pog.Returned(PeriodsRow), pog.QueryError) {
  let decoder = {
    use month <- decode.field(0, decode.int)
    use tariff <- decode.field(1, decode.string)
    decode.success(PeriodsRow(month:, tariff:))
  }

  "SELECT month, tariff FROM contracts.periods WHERE household = $1 ORDER BY month DESC
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Squirrel gives a parameter no null, so each of the last three is an array of
/// one or none.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_switch(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: String,
  arg_4: List(Int),
  arg_5: List(Int),
  arg_6: List(Int),
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Squirrel gives a parameter no null, so each of the last three is an array of
-- one or none.
INSERT INTO contracts.switches (household, number, stage, cents, overdue, starts)
VALUES ($1, $2, $3, ($4::bigint[])[1], ($5::integer[])[1], ($6::integer[])[1])
ON CONFLICT (household) DO UPDATE SET number = excluded.number, stage = excluded.stage,
  cents = excluded.cents, overdue = excluded.overdue, starts = excluded.starts
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.array(fn(value) { pog.int(value) }, arg_4))
  |> pog.parameter(pog.array(fn(value) { pog.int(value) }, arg_5))
  |> pog.parameter(pog.array(fn(value) { pog.int(value) }, arg_6))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_tariff` query
/// defined in `./src/contracts/sql/put_tariff.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_tariff(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: Int,
  arg_4: Int,
  arg_5: Bool,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO contracts.tariffs (tariff, day_price, night_price, monthly_fee, on_sale)
VALUES ($1, $2, $3, $4, $5)
ON CONFLICT (tariff) DO UPDATE SET on_sale = excluded.on_sale
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.bool(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_version` query
/// defined in `./src/contracts/sql/put_version.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_version(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO contracts.uses (household, month, version) VALUES ($1, $2, $3)
ON CONFLICT (household, month) DO UPDATE SET version = excluded.version
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `resting` query
/// defined in `./src/contracts/sql/resting.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type RestingRow {
  RestingRow(offer: String, switch: Option(Int))
}

/// What rests on an older version of this month: saved offers, and the open
/// switch, which has a number.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn resting(
  db: pog.Connection,
  o_household: String,
  m_onth: Int,
  arg_3: Int,
) -> Result(pog.Returned(RestingRow), pog.QueryError) {
  let decoder = {
    use offer <- decode.field(0, decode.string)
    use switch <- decode.field(1, decode.optional(decode.int))
    decode.success(RestingRow(offer:, switch:))
  }

  "-- What rests on an older version of this month: saved offers, and the open
-- switch, which has a number.
SELECT o.offer, o.switch
FROM contracts.offers o
JOIN contracts.offer_months m USING (household, offer)
LEFT JOIN contracts.switches s ON s.household = o.household AND s.number = o.switch
WHERE o.household = $1 AND m.month = $2 AND m.version < $3
  AND (o.standing = 'saved' OR s.open)
ORDER BY o.offer COLLATE \"C\"
"
  |> pog.query
  |> pog.parameter(pog.text(o_household))
  |> pog.parameter(pog.int(m_onth))
  |> pog.parameter(pog.int(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `switch` query
/// defined in `./src/contracts/sql/switch.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type SwitchRow {
  SwitchRow(
    number: Int,
    stage: String,
    cents: Option(Int),
    overdue: Option(Int),
    starts: Option(Int),
  )
}

/// Runs the `switch` query
/// defined in `./src/contracts/sql/switch.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn switch(
  db: pog.Connection,
  household: String,
) -> Result(pog.Returned(SwitchRow), pog.QueryError) {
  let decoder = {
    use number <- decode.field(0, decode.int)
    use stage <- decode.field(1, decode.string)
    use cents <- decode.field(2, decode.optional(decode.int))
    use overdue <- decode.field(3, decode.optional(decode.int))
    use starts <- decode.field(4, decode.optional(decode.int))
    decode.success(SwitchRow(number:, stage:, cents:, overdue:, starts:))
  }

  "SELECT number, stage, cents, overdue, starts FROM contracts.switches WHERE household = $1
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `switch_corrected` query
/// defined in `./src/contracts/sql/switch_corrected.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type SwitchCorrectedRow {
  SwitchCorrectedRow(corrected: Bool)
}

/// Runs the `switch_corrected` query
/// defined in `./src/contracts/sql/switch_corrected.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn switch_corrected(
  db: pog.Connection,
  household: String,
  o_switch: Int,
) -> Result(pog.Returned(SwitchCorrectedRow), pog.QueryError) {
  let decoder = {
    use corrected <- decode.field(0, decode.bool)
    decode.success(SwitchCorrectedRow(corrected:))
  }

  "SELECT EXISTS (
  SELECT FROM contracts.offers o
  JOIN contracts.offer_months m USING (household, offer)
  JOIN contracts.uses u USING (household, month)
  WHERE household = $1 AND o.switch = $2 AND u.version > m.version
) AS corrected
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.int(o_switch))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `switch_numbers` query
/// defined in `./src/contracts/sql/switch_numbers.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type SwitchNumbersRow {
  SwitchNumbersRow(taken: Int, ended: Int)
}

/// They are equal unless a switch is open, or accepted and still to start.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn switch_numbers(
  db: pog.Connection,
  household: String,
) -> Result(pog.Returned(SwitchNumbersRow), pog.QueryError) {
  let decoder = {
    use taken <- decode.field(0, decode.int)
    use ended <- decode.field(1, decode.int)
    decode.success(SwitchNumbersRow(taken:, ended:))
  }

  "-- They are equal unless a switch is open, or accepted and still to start.
SELECT
  coalesce((SELECT max(switch) FROM contracts.offers WHERE household = $1), 0) AS taken,
  coalesce((SELECT number FROM contracts.switches WHERE household = $1 AND NOT open), 0) AS ended
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `tariff` query
/// defined in `./src/contracts/sql/tariff.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type TariffRow {
  TariffRow(day_price: Int, night_price: Int, monthly_fee: Int, on_sale: Bool)
}

/// Runs the `tariff` query
/// defined in `./src/contracts/sql/tariff.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn tariff(
  db: pog.Connection,
  tariff: String,
) -> Result(pog.Returned(TariffRow), pog.QueryError) {
  let decoder = {
    use day_price <- decode.field(0, decode.int)
    use night_price <- decode.field(1, decode.int)
    use monthly_fee <- decode.field(2, decode.int)
    use on_sale <- decode.field(3, decode.bool)
    decode.success(TariffRow(day_price:, night_price:, monthly_fee:, on_sale:))
  }

  "SELECT day_price, night_price, monthly_fee, on_sale FROM contracts.tariffs WHERE tariff = $1
"
  |> pog.query
  |> pog.parameter(pog.text(tariff))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `tariff_of_switch` query
/// defined in `./src/contracts/sql/tariff_of_switch.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type TariffOfSwitchRow {
  TariffOfSwitchRow(
    tariff: String,
    day_price: Int,
    night_price: Int,
    monthly_fee: Int,
    on_sale: Bool,
  )
}

/// Runs the `tariff_of_switch` query
/// defined in `./src/contracts/sql/tariff_of_switch.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn tariff_of_switch(
  db: pog.Connection,
  household: String,
  switch: Int,
) -> Result(pog.Returned(TariffOfSwitchRow), pog.QueryError) {
  let decoder = {
    use tariff <- decode.field(0, decode.string)
    use day_price <- decode.field(1, decode.int)
    use night_price <- decode.field(2, decode.int)
    use monthly_fee <- decode.field(3, decode.int)
    use on_sale <- decode.field(4, decode.bool)
    decode.success(TariffOfSwitchRow(
      tariff:,
      day_price:,
      night_price:,
      monthly_fee:,
      on_sale:,
    ))
  }

  "SELECT tariff, day_price, night_price, monthly_fee, on_sale
FROM contracts.offers JOIN contracts.tariffs USING (tariff)
WHERE household = $1 AND switch = $2
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.int(switch))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `version` query
/// defined in `./src/contracts/sql/version.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type VersionRow {
  VersionRow(version: Int)
}

/// Runs the `version` query
/// defined in `./src/contracts/sql/version.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn version(
  db: pog.Connection,
  household: String,
  month: Int,
) -> Result(pog.Returned(VersionRow), pog.QueryError) {
  let decoder = {
    use version <- decode.field(0, decode.int)
    decode.success(VersionRow(version:))
  }

  "SELECT version FROM contracts.uses WHERE household = $1 AND month = $2
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.int(month))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `versions` query
/// defined in `./src/contracts/sql/versions.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type VersionsRow {
  VersionsRow(month: Int, version: Int)
}

/// Runs the `versions` query
/// defined in `./src/contracts/sql/versions.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn versions(
  db: pog.Connection,
  household: String,
) -> Result(pog.Returned(VersionsRow), pog.QueryError) {
  let decoder = {
    use month <- decode.field(0, decode.int)
    use version <- decode.field(1, decode.int)
    decode.success(VersionsRow(month:, version:))
  }

  "SELECT month, version FROM contracts.uses WHERE household = $1 ORDER BY month
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
