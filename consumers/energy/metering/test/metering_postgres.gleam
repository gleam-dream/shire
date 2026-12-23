//// The ports on PostgreSQL do what the ones in memory do, and the tables stop
//// a port that is wrong. Run in the database that `DATABASE_URL` names, with
//// this package's migrations and no rows: see `consumers/energy/run.sh`.

import envoy
import gleam/dict
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import metering.{type Metering, type Waits, Metering, Ports, Waits}
import metering/memory
import metering/meter.{AskNight, Basic, Booked, Exchanged, Install, Missed}
import metering/postgres
import metering/reading.{
  Confirm, Correct, Expect, Known, Reading, Record, Verify,
}
import metering/sql
import pog
import shire/conformance.{type Step, call, deliver}
import shire/error.{Constraint}
import shire/port
import shire/runtime.{Accepted, Owed}

/// January 2026.
const jan = 24_312

const months = [24_312, 24_313, 24_314, 24_315]

const most = 2_147_483_647

/// Nobody waits long here: a visit is at once, and so is its report.
fn waits() -> Waits {
  let soon = duration.milliseconds(300)
  Waits(until_visit: soon, to_report: soon, to_read: soon, to_look: soon)
}

/// Each step, and what it must come to on both stores. `today` is a time that
/// no booked visit has.
fn steps(app: Metering(mode)) -> List(#(Step, String)) {
  let Metering(meter:, reading:, closing:, ..) = app
  let later = deliver(within: duration.seconds(5))
  let never = timestamp.unix_epoch
  // Each version is announced, and here nobody listens.
  [
    #(call("ask 0", meter, AskNight("h1")), "refused NoMeter"),
    #(call("early", reading, Expect("h1", jan)), "refused NoMeter"),
    #(call("meter", meter, Install("h1", False)), "accepted Nil"),
    #(call("other", meter, Install("h2", True)), "accepted Nil"),
    #(call("ready", meter, AskNight("h2")), "accepted Nil"),
    // Nobody reports either visit.
    #(call("ask 1", meter, AskNight("h1")), "owed"),
    #(call("ask 2", meter, AskNight("h1")), "owed"),
    #(call("never", meter, Missed("h1", never)), "refused NoSuchVisit"),
    #(later, "accepted Nil"),
    #(later, "accepted Nil"),
    // The next question books a visit again, and that one succeeds.
    #(call("ask 3", meter, AskNight("h1")), "owed"),
    #(call("done", meter, Exchanged("h1")), "accepted Nil"),
    #(call("done 2", meter, Exchanged("h1")), "refused AlreadyReady"),

    #(call("month", reading, Expect("h1", -1)), "refused InvalidMonth"),
    #(call("less", reading, Record("h1", jan, 1, -1)), "refused InvalidUse"),
    #(
      call("more", reading, Record("h1", jan, most + 1, 1)),
      "refused InvalidUse",
    ),
    #(
      call("jan", reading, Record("h1", jan, most, most)),
      "accepted Changed(1)",
    ),
    #(later, "unheard"),
    #(call("expect", reading, Expect("h1", jan + 1)), "accepted CannotTell"),
    #(call("again", reading, Expect("h1", jan + 1)), "refused AlreadyExpected"),
    #(call("early 2", reading, Verify("h1", jan + 1)), "refused NotRecorded"),
    // Its deadline was long ago, so the estimate is due now.
    #(later, "accepted Changed(1)"),
    #(later, "unheard"),
    #(
      call("feb", reading, Record("h1", jan + 1, 90, 40)),
      "accepted Changed(2)",
    ),
    #(later, "unheard"),
    #(
      call("feb 2", reading, Record("h1", jan + 1, 90, 40)),
      "refused AlreadyRecorded",
    ),
    #(
      call("same", reading, Correct("h1", jan + 1, 90, 40)),
      "refused Unchanged",
    ),
    #(call("doubt 1", reading, Verify("h1", jan + 1)), "owed"),
    #(call("doubt 2", reading, Verify("h1", jan + 1)), "owed"),
    #(call("seen", reading, Confirm("h1", jan + 1)), "accepted Confirmed"),
    #(call("seen 2", reading, Confirm("h1", jan + 1)), "refused NotVerifying"),
    #(call("doubt 3", reading, Verify("h1", jan + 1)), "owed"),
    #(later, "accepted CannotTell"),
    #(call("doubt 4", reading, Verify("h1", jan + 1)), "owed"),
    #(
      call("fixed", reading, Correct("h1", jan + 1, 80, 40)),
      "accepted Changed(3)",
    ),
    #(later, "unheard"),
    // A household is not deleted while somebody is owed an answer.
    #(call("third", meter, Install("h3", False)), "accepted Nil"),
    #(
      call("third jan", reading, Record("h3", jan, 1, 1)),
      "accepted Changed(1)",
    ),
    #(later, "unheard"),
    #(call("doubt 5", reading, Verify("h3", jan)), "owed"),
    #(call("closing 1", closing, "h3"), "refused Nil"),
    #(call("seen 3", reading, Confirm("h3", jan)), "accepted Confirmed"),
    #(call("ask 4", meter, AskNight("h3")), "owed"),
    #(call("closing 2", closing, "h3"), "refused Nil"),
    #(call("done 3", meter, Exchanged("h3")), "accepted Nil"),
    #(call("closing 3", closing, "h3"), "accepted Nil"),
    // The last month that there is, and the first one after it.
    #(call("end", reading, Expect("h1", 119_999)), "accepted CannotTell"),
    #(call("past", reading, Expect("h1", 120_000)), "refused InvalidMonth"),
  ]
}

pub fn main() -> Nil {
  let name = process.new_name("metering")
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let assert Ok(config) = pog.url_config(name, url)
  let assert Ok(_) = pog.start(config)
  both_stores_agree(name)
  the_tables_stop_a_wrong_port(name)
}

fn both_stores_agree(name: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = metering.new(postgres.ports(), waits())
  let assert Ok(store) = runtime.open(app.definition, name)
  let assert Ok(model) = metering.new(memory.ports(), waits())
  let empty = runtime.memory(model.definition, memory.no_meters())
  let #(ours, outcomes) = list.unzip(steps(app))
  let #(theirs, _) = list.unzip(steps(model))
  let read = fn(store) {
    let assert Ok(all) = {
      use db <- runtime.read(store)
      use meters <- result.try(
        list.try_map(["h1", "h2", "h3"], postgres.meter(db, _)),
      )
      use months <- result.map(
        list.try_map(months, postgres.month(db, "h1", _)),
      )
      #(meters, months)
    }
    all
  }
  let model_read = fn(store) {
    let all: memory.Meters = runtime.data(store)
    #(
      list.map(["h1", "h2", "h3"], fn(household) {
        option.from_result(dict.get(all.meters, household))
      }),
      list.map(months, fn(month) {
        option.from_result(dict.get(all.months, #("h1", month)))
      }),
    )
  }
  let came =
    conformance.run(
      postgres: conformance.side(runtime.checked(store), read, ours),
      memory: conformance.side(runtime.checked(empty), model_read, theirs),
    )
  case came {
    Error(difference) -> panic as difference
    Ok(came) -> {
      use #(came, expected) <- list.each(list.zip(came, outcomes))
      let assert True = came == expected as { came <> ", not " <> expected }
      Nil
    }
  }
  let assert Ok(year) = postgres.year(store, "h1", before: 119_999)
  assert list.map(year, fn(month) { month.0 }) == [jan + 1, jan]
  assert postgres.households(store) == Ok(["h1", "h2"])
  io.println("metering: both stores came to the same after each step")
}

/// Ports that forget something, each with the constraint that it breaks.
fn the_tables_stop_a_wrong_port(name: process.Name(pog.Message)) -> Nil {
  let good = postgres.ports()
  let wrong_reading = fn(put) {
    port.postgres(
      load: fn(db, c: reading.Command) {
        use month <- result.map(postgres.month(db, c.household, c.month))
        #(month, reading.Facts(has_meter: True, earlier: []))
      },
      save: fn(db, s: port.Step(reading.Command, _, _)) {
        let assert Known(Reading(day_kwh:, night_kwh:, version:, ..), _) =
          s.change
        port.wrote(
          db,
          put(
            _,
            s.command.household,
            s.command.month,
            day_kwh,
            night_kwh,
            version,
          ),
          rows: 1,
        )
      },
    )
  }
  let doubted = fn(put, id, household) {
    let ports = Ports(..good, reading: wrong_reading(put))
    let assert Ok(app) = metering.new(ports, waits())
    let assert Ok(store) = runtime.open(app.definition, name)
    let command = Record(household, jan + 5, 1, 1)
    let assert Error(fault) = runtime.submit(store, id, app.reading, command)
    fault
  }
  // It does not say that the number is a correction, or invents a household.
  let as_corrected = fn(db, household, month, day, night, version) {
    sql.put_reading(
      db,
      household,
      month,
      day,
      night,
      sql.Corrected,
      version,
      False,
    )
  }
  let as_measured = fn(db, household, month, day, night, version) {
    sql.put_reading(
      db,
      household,
      month,
      day,
      night,
      sql.Measured,
      version,
      False,
    )
  }
  assert doubted(as_corrected, "wrong 1", "h1")
    == Constraint("readings_corrected_later")
  assert doubted(as_measured, "wrong 2", "nobody")
    == Constraint("readings_household_fkey")

  // It books a visit and forgets when.
  let forgetful =
    port.postgres(
      load: fn(_, _) { Ok(#(option.Some(Basic), Nil)) },
      save: fn(db, s: port.Step(meter.Command, _, _)) {
        let assert Booked(..) = s.change
        port.wrote(
          db,
          sql.put_meter(_, s.command.household, sql.Booked, [], False),
          rows: 1,
        )
      },
    )
  let assert Ok(app) = metering.new(Ports(..good, meter: forgetful), waits())
  let assert Ok(store) = runtime.open(app.definition, name)
  assert runtime.submit(store, "wrong 3", app.meter, AskNight("h1"))
    == Error(Constraint("meters_visit_if_booked"))

  // None of them kept anything, and their IDs are free.
  let assert Ok(app) = metering.new(good, waits())
  let assert Ok(store) = runtime.open(app.definition, name)
  let assert Ok(#(_, Accepted(_))) =
    runtime.submit(store, "wrong 1", app.reading, Record("h1", jan + 5, 1, 1))
  let assert Ok(#(_, Owed)) =
    runtime.submit(store, "wrong 2", app.reading, Verify("h1", jan + 5))
  io.println("metering: the tables stopped three wrong ports")
}
