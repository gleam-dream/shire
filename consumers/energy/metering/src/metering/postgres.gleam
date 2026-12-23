//// The ports on PostgreSQL, and what the application reads outside a turn.

import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import metering.{type Ports, Ports}
import metering/meter.{type Meter, Basic, Booked, Ready, Unable}
import metering/reading.{
  type Month, type Reading, Corrected, Estimated, Facts, Known, Measured,
  Missing, Reading,
}
import metering/sql
import shire/error.{type Fault}
import shire/port.{type Db, type Failure, type Postgres, type Step, type Writing}
import shire/runtime.{type Store}

pub fn ports() -> Ports(Postgres) {
  Ports(
    meter: port.postgres(
      load: fn(db, c: meter.Command) {
        use meter <- result.map(meter(db, c.household))
        #(meter, Nil)
      },
      save: save_meter,
    ),
    reading: port.postgres(
      load: fn(db, c: reading.Command) {
        use month <- result.try(month(db, c.household, c.month))
        use meter <- result.try(port.one(db, sql.has_meter(_, c.household)))
        use year <- result.map(last_year(db, c.household, c.month))
        #(
          month,
          Facts(has_meter: meter.found, earlier: list.map(year, fn(m) { m.1 })),
        )
      },
      save: save_month,
    ),
    closing: port.postgres(
      load: closing,
      save: fn(db, s: Step(String, Bool, Nil)) {
        use <- bool.guard(!s.before, Ok(Nil))
        port.wrote(db, sql.forget(_, s.command), rows: 1)
      },
    ),
  )
}

/// Whether the household has a meter, without which it has no month, and whether
/// somebody is owed an answer about it.
pub fn closing(
  db: Db(access),
  household: String,
) -> Result(#(Bool, Bool), Failure) {
  use found <- result.map(port.one(db, sql.kept(_, household)))
  #(found.has_meter, found.owes)
}

pub fn meter(
  db: Db(access),
  household: String,
) -> Result(Option(Meter), Failure) {
  use row <- result.try(port.optional(db, sql.meter(_, household)))
  case row {
    None -> Ok(None)
    Some(row) ->
      case row.state, row.visit_at {
        sql.Basic, _ -> Ok(Some(Basic))
        sql.Ready, _ -> Ok(Some(Ready))
        sql.Unable, _ -> Ok(Some(Unable))
        sql.Booked, Some(visit) -> Ok(Some(Booked(visit, row.missed_before)))
        sql.Booked, None -> Error(port.unexpected("a booking without a visit"))
      }
  }
}

/// Every household that has a meter.
pub fn households(store: Store(Postgres)) -> Result(List(String), Fault) {
  use db <- runtime.read(store)
  use rows <- result.map(port.rows(db, sql.households))
  list.map(rows, fn(row) { row.household })
}

fn save_meter(
  db: Db(Writing),
  s: Step(meter.Command, Option(Meter), Meter),
) -> Result(Nil, Failure) {
  let #(state, visit, missed_before) = case s.change {
    Basic -> #(sql.Basic, [], False)
    Booked(visit, missed_before) -> #(sql.Booked, [visit], missed_before)
    Ready -> #(sql.Ready, [], False)
    Unable -> #(sql.Unable, [], False)
  }
  // A question may leave the meter as it was.
  use <- bool.guard(s.before == Some(s.change), Ok(Nil))
  port.wrote(
    db,
    sql.put_meter(_, s.command.household, state, visit, missed_before),
    rows: 1,
  )
}

pub fn month(
  db: Db(access),
  household: String,
  month: Int,
) -> Result(Option(Month), Failure) {
  use row <- result.map(port.optional(db, sql.month(_, household, month)))
  use r <- option.map(row)
  case stored(r.day_kwh, r.night_kwh, r.kind, r.version) {
    Some(reading) -> Known(reading, r.verifying)
    None -> Missing
  }
}

fn save_month(
  db: Db(Writing),
  s: Step(reading.Command, Option(Month), Month),
) -> Result(Nil, Failure) {
  let #(household, month) = #(s.command.household, s.command.month)
  use <- bool.guard(s.before == Some(s.change), Ok(Nil))
  case s.change {
    Missing -> port.wrote(db, sql.expect(_, household, month), rows: 1)
    Known(Reading(day, night, kind, version), verifying) -> {
      let kind = case kind {
        Measured -> sql.Measured
        Estimated -> sql.Estimated
        Corrected -> sql.Corrected
      }
      port.wrote(
        db,
        sql.put_reading(
          _,
          household,
          month,
          day,
          night,
          kind,
          version,
          verifying,
        ),
        rows: 1,
      )
    }
  }
}

/// The last twelve months with a reading before this one, the last one first.
pub fn year(
  store: Store(Postgres),
  household: String,
  before before: Int,
) -> Result(List(#(Int, Reading)), Fault) {
  runtime.read(store, last_year(_, household, before))
}

fn last_year(
  db: Db(access),
  household: String,
  before: Int,
) -> Result(List(#(Int, Reading)), Failure) {
  use rows <- result.map(port.rows(db, sql.year(_, household, before)))
  use r <- list.filter_map(rows)
  stored(r.day_kwh, r.night_kwh, r.kind, r.version)
  |> option.map(fn(reading) { #(r.month, reading) })
  |> option.to_result(Nil)
}

/// The four are there, or none is: a constraint of the table says so.
fn stored(
  day_kwh: Option(Int),
  night_kwh: Option(Int),
  kind: Option(sql.ReadingKind),
  version: Option(Int),
) -> Option(Reading) {
  case day_kwh, night_kwh, kind, version {
    Some(day), Some(night), Some(kind), Some(version) -> {
      let kind = case kind {
        sql.Measured -> Measured
        sql.Estimated -> Estimated
        sql.Corrected -> Corrected
      }
      Some(Reading(day, night, kind, version))
    }
    _, _, _, _ -> None
  }
}
