//// This module contains the code to run the sql queries defined in
//// `./src/metering/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import gleam/option.{type Option}
import gleam/time/timestamp.{type Timestamp}
import pog

/// Runs the `expect` query
/// defined in `./src/metering/sql/expect.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn expect(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO metering.readings (household, month) VALUES ($1, $2)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `forget` query
/// defined in `./src/metering/sql/forget.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn forget(
  db: pog.Connection,
  household: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "WITH months AS (DELETE FROM metering.readings WHERE household = $1)
DELETE FROM metering.meters WHERE household = $1
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `has_meter` query
/// defined in `./src/metering/sql/has_meter.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type HasMeterRow {
  HasMeterRow(found: Bool)
}

/// Runs the `has_meter` query
/// defined in `./src/metering/sql/has_meter.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn has_meter(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(HasMeterRow), pog.QueryError) {
  let decoder = {
    use found <- decode.field(0, decode.bool)
    decode.success(HasMeterRow(found:))
  }

  "SELECT EXISTS (SELECT FROM metering.meters WHERE household = $1) AS found
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `households` query
/// defined in `./src/metering/sql/households.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type HouseholdsRow {
  HouseholdsRow(household: String)
}

/// Runs the `households` query
/// defined in `./src/metering/sql/households.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn households(
  db: pog.Connection,
) -> Result(pog.Returned(HouseholdsRow), pog.QueryError) {
  let decoder = {
    use household <- decode.field(0, decode.string)
    decode.success(HouseholdsRow(household:))
  }

  "SELECT household FROM metering.meters ORDER BY household
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `kept` query
/// defined in `./src/metering/sql/kept.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type KeptRow {
  KeptRow(has_meter: Bool, owes: Bool)
}

/// Whether the household has a meter, without which it has no month, and whether
/// somebody waits for an answer: about its meter until the visit, or about a month
/// until somebody has looked.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn kept(
  db: pog.Connection,
  household: String,
) -> Result(pog.Returned(KeptRow), pog.QueryError) {
  let decoder = {
    use has_meter <- decode.field(0, decode.bool)
    use owes <- decode.field(1, decode.bool)
    decode.success(KeptRow(has_meter:, owes:))
  }

  "-- Whether the household has a meter, without which it has no month, and whether
-- somebody waits for an answer: about its meter until the visit, or about a month
-- until somebody has looked.
SELECT
  EXISTS (SELECT FROM metering.meters WHERE household = $1) AS \"has_meter!\",
  EXISTS (SELECT FROM metering.meters WHERE household = $1 AND state = 'booked')
    OR EXISTS (SELECT FROM metering.readings WHERE household = $1 AND verifying) AS \"owes!\"
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `meter` query
/// defined in `./src/metering/sql/meter.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type MeterRow {
  MeterRow(state: MeterState, visit_at: Option(Timestamp), missed_before: Bool)
}

/// Runs the `meter` query
/// defined in `./src/metering/sql/meter.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn meter(
  db: pog.Connection,
  household: String,
) -> Result(pog.Returned(MeterRow), pog.QueryError) {
  let decoder = {
    use state <- decode.field(0, meter_state_decoder())
    use visit_at <- decode.field(1, decode.optional(pog.timestamp_decoder()))
    use missed_before <- decode.field(2, decode.bool)
    decode.success(MeterRow(state:, visit_at:, missed_before:))
  }

  "SELECT state, visit_at, missed_before FROM metering.meters WHERE household = $1
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `month` query
/// defined in `./src/metering/sql/month.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type MonthRow {
  MonthRow(
    day_kwh: Option(Int),
    night_kwh: Option(Int),
    kind: Option(ReadingKind),
    version: Option(Int),
    verifying: Bool,
  )
}

/// Runs the `month` query
/// defined in `./src/metering/sql/month.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn month(
  db: pog.Connection,
  household: String,
  month: Int,
) -> Result(pog.Returned(MonthRow), pog.QueryError) {
  let decoder = {
    use day_kwh <- decode.field(0, decode.optional(decode.int))
    use night_kwh <- decode.field(1, decode.optional(decode.int))
    use kind <- decode.field(2, decode.optional(reading_kind_decoder()))
    use version <- decode.field(3, decode.optional(decode.int))
    use verifying <- decode.field(4, decode.bool)
    decode.success(MonthRow(day_kwh:, night_kwh:, kind:, version:, verifying:))
  }

  "SELECT day_kwh, night_kwh, kind, version, verifying
FROM metering.readings WHERE household = $1 AND month = $2
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.int(month))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// The third parameter holds one visit or none: Squirrel has no nullable parameter.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_meter(
  db: pog.Connection,
  arg_1: String,
  arg_2: MeterState,
  arg_3: List(Timestamp),
  arg_4: Bool,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- The third parameter holds one visit or none: Squirrel has no nullable parameter.
INSERT INTO metering.meters (household, state, visit_at, missed_before)
VALUES ($1, $2, ($3::timestamp[])[1], $4)
ON CONFLICT (household) DO UPDATE
SET state = excluded.state, visit_at = excluded.visit_at,
  missed_before = excluded.missed_before
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(meter_state_encoder(arg_2))
  |> pog.parameter(pog.array(fn(value) { pog.timestamp(value) }, arg_3))
  |> pog.parameter(pog.bool(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_reading` query
/// defined in `./src/metering/sql/put_reading.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_reading(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: Int,
  arg_4: Int,
  arg_5: ReadingKind,
  arg_6: Int,
  arg_7: Bool,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO metering.readings (household, month, day_kwh, night_kwh, kind, version, verifying)
VALUES ($1, $2, $3, $4, $5, $6, $7)
ON CONFLICT (household, month) DO UPDATE
SET day_kwh = excluded.day_kwh, night_kwh = excluded.night_kwh,
  kind = excluded.kind, version = excluded.version, verifying = excluded.verifying
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(reading_kind_encoder(arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.parameter(pog.bool(arg_7))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `year` query
/// defined in `./src/metering/sql/year.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type YearRow {
  YearRow(
    month: Int,
    day_kwh: Option(Int),
    night_kwh: Option(Int),
    kind: Option(ReadingKind),
    version: Option(Int),
  )
}

/// Runs the `year` query
/// defined in `./src/metering/sql/year.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn year(
  db: pog.Connection,
  household: String,
  arg_2: Int,
) -> Result(pog.Returned(YearRow), pog.QueryError) {
  let decoder = {
    use month <- decode.field(0, decode.int)
    use day_kwh <- decode.field(1, decode.optional(decode.int))
    use night_kwh <- decode.field(2, decode.optional(decode.int))
    use kind <- decode.field(3, decode.optional(reading_kind_decoder()))
    use version <- decode.field(4, decode.optional(decode.int))
    decode.success(YearRow(month:, day_kwh:, night_kwh:, kind:, version:))
  }

  "SELECT month, day_kwh, night_kwh, kind, version
FROM metering.readings WHERE household = $1 AND month < $2 AND version IS NOT NULL
ORDER BY month DESC LIMIT 12
"
  |> pog.query
  |> pog.parameter(pog.text(household))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

// --- Enums -------------------------------------------------------------------

/// Corresponds to the Postgres `meter_state` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type MeterState {
  Unable
  Ready
  Booked
  Basic
}

fn meter_state_decoder() -> decode.Decoder(MeterState) {
  use meter_state <- decode.then(decode.string)
  case meter_state {
    "unable" -> decode.success(Unable)
    "ready" -> decode.success(Ready)
    "booked" -> decode.success(Booked)
    "basic" -> decode.success(Basic)
    _ -> decode.failure(Unable, "MeterState")
  }
}

fn meter_state_encoder(meter_state) -> pog.Value {
  case meter_state {
    Unable -> "unable"
    Ready -> "ready"
    Booked -> "booked"
    Basic -> "basic"
  }
  |> pog.text
}

/// Corresponds to the Postgres `reading_kind` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ReadingKind {
  Corrected
  Estimated
  Measured
}

fn reading_kind_decoder() -> decode.Decoder(ReadingKind) {
  use reading_kind <- decode.then(decode.string)
  case reading_kind {
    "corrected" -> decode.success(Corrected)
    "estimated" -> decode.success(Estimated)
    "measured" -> decode.success(Measured)
    _ -> decode.failure(Corrected, "ReadingKind")
  }
}

fn reading_kind_encoder(reading_kind) -> pog.Value {
  case reading_kind {
    Corrected -> "corrected"
    Estimated -> "estimated"
    Measured -> "measured"
  }
  |> pog.text
}
