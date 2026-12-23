import gleam/dict
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import gleeunit
import metering.{type Metering}
import metering/memory.{type Meters}
import metering/meter.{
  AskNight, Basic, Booked, Exchanged, Install, Missed, NotExchanged, Ready,
  Unable,
}
import metering/reading.{
  type Month, CannotTell, Changed, Confirm, Confirmed, Correct, Corrected,
  Estimated, Expect, Known, Measured, Missing, Reading, Record, Verify,
}
import shire/port.{type Memory}
import shire/runtime.{
  type Outcome, type Store, Accepted, Open, Owed, Refused, Settled,
}
import shire/schedule
import shire/simulation
import shire/workflow.{type Address}

pub fn main() -> Nil {
  gleeunit.main()
}

/// From 0 on.
fn numbers(count: Int) -> List(Int) {
  list.repeat(Nil, count) |> list.index_map(fn(_, n) { n })
}

const jan = 24_312

const feb = 24_313

const mar = 24_314

const apr = 24_315

/// Days of 2026: the first is day 0.
fn day(n: Int) -> Timestamp {
  let assert Ok(start) = timestamp.parse_rfc3339("2026-01-01T00:00:00Z")
  timestamp.add(start, duration.hours(24 * n))
}

/// The household `h` has a meter that cannot count the night, and it is the
/// first of January 2026.
fn begin() -> #(Metering(Memory(Meters)), Store(Memory(Meters))) {
  let assert Ok(app) = metering.new(memory.ports(), metering.waits())
  let empty = runtime.memory(app.definition, memory.no_meters())
  let assert Ok(store) = runtime.at(runtime.checked(empty), day(0))
  #(app, submit(store, "meter", app.meter, Install("h", False), Accepted(Nil)))
}

fn submit(
  store: Store(Memory(Meters)),
  id: String,
  address: Address(c, a, r),
  command: c,
  expected: Outcome(a, r),
) -> Store(Memory(Meters)) {
  let assert Ok(#(store, came)) = runtime.submit(store, id, address, command)
  assert #(id, came) == #(id, expected)
  store
}

/// Move the clock, and deliver every deadline that is due by then.
fn wait(
  store: Store(Memory(Meters)),
  until: Timestamp,
) -> Store(Memory(Meters)) {
  let assert Ok(store) = runtime.at(store, until)
  let assert Ok(ready) = runtime.ready(store, 100)
  use store, ticket <- list.fold(ready, store)
  case runtime.workflow(ticket) {
    "meter" | "reading" -> {
      let assert Ok(#(store, _)) = runtime.deliver(store, ticket)
      store
    }
    _event -> store
  }
}

/// No deadline is left, however long one waits.
fn nothing_due(store: Store(Memory(Meters))) -> Nil {
  let assert Ok(store) = runtime.at(store, day(9999))
  let assert Ok(ready) = runtime.ready(store, 100)
  assert announced(store) == list.length(ready)
}

fn month(store: Store(Memory(Meters)), month: Int) -> Month {
  let assert Ok(month) = dict.get(runtime.data(store).months, #("h", month))
  month
}

fn known(day: Int, night: Int, kind: reading.Kind, version: Int) -> Month {
  Known(Reading(day, night, kind, version), verifying: False)
}

fn the_meter(store: Store(Memory(Meters))) -> meter.Meter {
  let assert Ok(meter) = dict.get(runtime.data(store).meters, "h")
  meter
}

/// How many versions were announced.
fn announced(store: Store(Memory(Meters))) -> Int {
  let assert Ok(ready) = runtime.ready(store, 100)
  list.count(ready, fn(ticket) {
    !list.contains(["meter", "reading"], runtime.workflow(ticket))
  })
}

// --- readings ----------------------------------------------------------------

pub fn a_month_is_recorded_once_and_corrected_test() {
  let #(app, store) = begin()
  let most = 2_147_483_647
  let store = {
    use store, #(id, command, expected) <- list.fold(
      [
        #("nobody", Record("x", jan, 1, 1), Refused(reading.NoMeter)),
        #("before", Record("h", -1, 1, 1), Refused(reading.InvalidMonth)),
        #("after", Record("h", 120_000, 1, 1), Refused(reading.InvalidMonth)),
        #("less", Record("h", jan, 1, -1), Refused(reading.InvalidUse)),
        #("more", Record("h", jan, most + 1, 1), Refused(reading.InvalidUse)),
        #("early", Correct("h", jan, 1, 1), Refused(reading.NotRecorded)),
        #("jan", Record("h", jan, 210, 100), Accepted(Changed(1))),
        // The same ID and command returns what was recorded, and does nothing.
        #("jan", Record("h", jan, 210, 100), Accepted(Changed(1))),
        #("twice", Record("h", jan, 1, 1), Refused(reading.AlreadyRecorded)),
        #("same", Correct("h", jan, 210, 100), Refused(reading.Unchanged)),
        #("fixed", Correct("h", jan, 190, 100), Accepted(Changed(2))),
        #("again", Correct("h", jan, 180, 100), Accepted(Changed(3))),
      ],
      store,
    )
    submit(store, id, app.reading, command, expected)
  }
  assert month(store, jan) == known(180, 100, Corrected, 3)
  assert announced(store) == 3
  let assert Error(_) =
    runtime.submit(store, "jan", app.reading, Record("h", jan, 1, 1))
}

pub fn a_month_nobody_read_is_estimated_test() {
  let #(app, store) = begin()
  let store =
    [jan, feb, mar]
    |> list.fold(store, fn(store, month) {
      let id = "expect " <> string.inspect(month)
      submit(store, id, app.reading, Expect("h", month), Accepted(CannotTell))
    })
    |> submit(
      "jan",
      app.reading,
      Record("h", jan, 200, 100),
      Accepted(Changed(1)),
    )
    |> submit(
      "feb",
      app.reading,
      Record("h", feb, 101, 50),
      Accepted(Changed(1)),
    )
  // March ends on day 90, and there are ten days to read the meter.
  let store = wait(store, timestamp.add(day(100), duration.milliseconds(-1)))
  assert month(store, mar) == Missing
  let store = wait(store, day(100))
  assert month(store, jan) == known(200, 100, Measured, 1)
  assert month(store, feb) == known(101, 50, Measured, 1)
  assert month(store, mar) == known(150, 75, Estimated, 1)
  assert announced(store) == 3
  // What is read later takes the place of the estimate.
  let store =
    submit(
      store,
      "mar",
      app.reading,
      Record("h", mar, 90, 40),
      Accepted(Changed(2)),
    )
  assert month(store, mar) == known(90, 40, Corrected, 2)
}

pub fn a_month_that_was_read_is_not_estimated_test() {
  let #(app, store) = begin()
  store
  |> submit("e", app.reading, Expect("h", jan), Accepted(CannotTell))
  |> submit("r", app.reading, Record("h", jan, 9, 9), Accepted(Changed(1)))
  |> nothing_due
}

pub fn a_first_month_nobody_read_is_estimated_as_nothing_test() {
  let #(app, store) = begin()
  let store =
    submit(store, "e", app.reading, Expect("h", jan), Accepted(CannotTell))
    |> wait(day(41))
  assert month(store, jan) == known(0, 0, Estimated, 1)
}

/// January is known, and somebody has doubted it on day 40 and on day 45.
fn doubted() -> #(Metering(Memory(Meters)), Store(Memory(Meters))) {
  let #(app, store) = begin()
  let store =
    submit(
      store,
      "jan",
      app.reading,
      Record("h", jan, 210, 100),
      Accepted(Changed(1)),
    )
    |> wait(day(40))
    |> submit("doubt 1", app.reading, Verify("h", jan), Owed)
    |> wait(day(45))
    |> submit("doubt 2", app.reading, Verify("h", jan), Owed)
  #(app, store)
}

fn told(
  store: Store(Memory(Meters)),
  address: Address(c, a, r),
  ids: List(String),
  expected: runtime.Settlement(a, r),
) -> Nil {
  use id <- list.each(ids)
  assert runtime.settlement(store, id, address) == Ok(Some(expected))
}

pub fn a_visitor_confirms_what_was_doubted_test() {
  let #(app, store) = doubted()
  told(store, app.reading, ["doubt 1", "doubt 2"], Open)
  let store =
    submit(store, "seen", app.reading, Confirm("h", jan), Accepted(Confirmed))
  told(store, app.reading, ["doubt 1", "doubt 2"], Settled(Ok(Confirmed)))
  nothing_due(store)
  assert month(store, jan) == known(210, 100, Measured, 1)
  assert announced(store) == 1
  submit(
    store,
    "seen again",
    app.reading,
    Confirm("h", jan),
    Refused(reading.NotVerifying),
  )
}

pub fn a_visitor_finds_another_number_test() {
  let #(app, store) = doubted()
  let store =
    submit(
      store,
      "seen",
      app.reading,
      Correct("h", jan, 190, 100),
      Accepted(Changed(2)),
    )
  told(store, app.reading, ["doubt 1", "doubt 2"], Settled(Ok(Changed(2))))
  assert month(store, jan) == known(190, 100, Corrected, 2)
  assert announced(store) == 2
}

pub fn nobody_looks_after_a_doubt_test() {
  let #(app, store) = doubted()
  // The second doubt does not move the deadline of the first.
  let store = wait(store, timestamp.add(day(54), duration.milliseconds(-1)))
  told(store, app.reading, ["doubt 1", "doubt 2"], Open)
  let store = wait(store, day(54))
  told(store, app.reading, ["doubt 1", "doubt 2"], Settled(Ok(CannotTell)))
  assert month(store, jan) == known(210, 100, Measured, 1)
}

pub fn only_a_known_month_is_doubted_test() {
  let #(app, store) = begin()
  let refused = Refused(reading.NotRecorded)
  store
  |> submit("none", app.reading, Verify("h", jan), refused)
  |> submit("expect", app.reading, Expect("h", jan), Accepted(CannotTell))
  |> submit("missing", app.reading, Verify("h", jan), refused)
}

// --- the meter ---------------------------------------------------------------

/// Two switches have asked on days 0 and 5.
fn asked() -> #(Metering(Memory(Meters)), Store(Memory(Meters))) {
  let #(app, store) = begin()
  let store =
    submit(store, "ask 1", app.meter, AskNight("h"), Owed)
    |> wait(day(5))
    |> submit("ask 2", app.meter, AskNight("h"), Owed)
  assert the_meter(store) == Booked(day(14), missed_before: False)
  #(app, store)
}

pub fn one_exchange_answers_both_questions_test() {
  let #(app, store) = asked()
  let store =
    submit(store, "done", app.meter, Exchanged("h"), Accepted(Nil))
    |> submit("ask 3", app.meter, AskNight("h"), Accepted(Nil))
  nothing_due(store)
  told(store, app.meter, ["ask 1", "ask 2"], Settled(Ok(Nil)))
  assert the_meter(store) == Ready
}

pub fn a_second_missed_visit_ends_the_exchange_test() {
  let #(app, store) = asked()
  let gone = Missed("h", day(14))
  let store =
    submit(store, "gone", app.meter, gone, Accepted(Nil))
    |> submit("told twice", app.meter, gone, Refused(meter.NoSuchVisit))
  assert the_meter(store) == Booked(day(28), missed_before: True)
  told(store, app.meter, ["ask 1", "ask 2"], Open)
  // Nobody reports the second visit, which counts as missed a day later.
  let store = wait(store, timestamp.add(day(29), duration.milliseconds(-1)))
  told(store, app.meter, ["ask 1", "ask 2"], Open)
  let store = wait(store, day(29))
  assert the_meter(store) == Unable
  told(store, app.meter, ["ask 1", "ask 2"], Settled(Error(NotExchanged)))
  // Another switch may try again.
  let store = submit(store, "ask 3", app.meter, AskNight("h"), Owed)
  assert the_meter(store) == Booked(day(43), missed_before: False)
}

pub fn the_other_answers_of_a_meter_test() {
  let #(app, store) = begin()
  assert the_meter(store) == Basic
  store
  |> submit("none", app.meter, AskNight("x"), Refused(meter.NoMeter))
  |> submit("two", app.meter, Install("h", True), Refused(meter.HasMeter))
  |> submit("no", app.meter, Missed("h", day(0)), Refused(meter.NoSuchVisit))
  |> submit("done", app.meter, Exchanged("h"), Accepted(Nil))
  |> submit("again", app.meter, Exchanged("h"), Refused(meter.AlreadyReady))
  |> submit("new", app.meter, Install("n", True), Accepted(Nil))
  |> submit("ready", app.meter, AskNight("n"), Accepted(Nil))
}

// --- any order ---------------------------------------------------------------

type World {
  World(
    meter: Result(meter.Meter, Nil),
    months: List(Month),
    /// What each question was told, or `None` if it was not asked or was
    /// answered at once.
    asked: List(Told(Nil, meter.Refusal)),
    doubted: List(Told(reading.Answer, reading.Refusal)),
  )
}

type Told(a, r) =
  option.Option(runtime.Settlement(a, r))

fn settlements(
  store: Store(Memory(Meters)),
  address: Address(c, a, r),
  ids: List(String),
) -> List(Told(a, r)) {
  use id <- list.map(ids)
  let assert Ok(found) = runtime.settlement(store, id, address)
  found
}

const questions = ["ask 1", "ask 2", "ask 3"]

const doubts = ["doubt 1", "doubt 2"]

/// Whoever is owed an answer is so exactly while an exchange or a visit is
/// under way.
fn owed_while_it_waits(world: World) -> Result(Nil, String) {
  let exchange = case world.meter {
    Ok(Booked(..)) -> True
    _ -> False
  }
  let looking =
    list.any(world.months, fn(month) {
      case month {
        Known(verifying:, ..) -> verifying
        Missing -> False
      }
    })
  use _ <- result.try(case list.contains(world.asked, Some(Open)) == exchange {
    True -> Ok(Nil)
    False -> Error("a question about the meter waits for nothing")
  })
  case list.contains(world.doubted, Some(Open)) == looking {
    True -> Ok(Nil)
    False -> Error("a doubt waits for nothing")
  }
}

fn nobody_waits(world: World) -> Result(Nil, String) {
  let waits =
    list.contains(world.asked, Some(Open))
    || list.contains(world.doubted, Some(Open))
    || list.contains(world.months, Missing)
  case waits {
    False -> Ok(Nil)
    True -> Error("somebody waits for ever")
  }
}

pub fn nobody_waits_for_ever_test() {
  let #(app, store) = begin()
  let reading = fn(id, command) { simulation.call(id, app.reading, command) }
  let meter = fn(id, command) { simulation.call(id, app.meter, command) }
  let see = fn(_, store) {
    let data: Meters = runtime.data(store)
    World(
      meter: dict.get(data.meters, "h"),
      months: dict.values(data.months),
      asked: settlements(store, app.meter, questions),
      doubted: settlements(store, app.reading, doubts),
    )
  }
  let assert Ok(sim) =
    simulation.new(
      world: World(Error(Nil), [], [], []),
      contexts: [simulation.context(store, see)],
      links: [],
      calls: [
        meter("ask 1", AskNight("h")),
        meter("ask 2", AskNight("h")),
        meter("ask 3", AskNight("h")),
        meter("gone", Missed("h", day(14))),
        meter("done", Exchanged("h")),
        reading("expect", Expect("h", jan)),
        reading("jan", Record("h", jan, 210, 100)),
        reading("fixed", Correct("h", jan, 190, 100)),
        reading("doubt 1", Verify("h", jan)),
        reading("doubt 2", Verify("h", jan)),
        reading("seen", Confirm("h", jan)),
        reading("apr", Expect("h", apr)),
      ],
      always: owed_while_it_waits,
      idle: fn(_) { Ok(Nil) },
      settled: nobody_waits,
    )
  let runs = {
    use seed <- list.map(numbers(300))
    case simulation.explore(sim, seed, 40) {
      Ok(run) -> run
      Error(failure) -> panic as schedule.show(failure)
    }
  }
  // Runs that never came to these would prove nothing.
  use outcome <- list.each([
    "accepted Confirmed", "accepted Changed(1)", "accepted Changed(2)",
    "accepted CannotTell", "refused NoSuchVisit",
  ])
  let met =
    list.any(runs, fn(run) {
      list.any(run.trace, fn(frame) {
        list.any(frame.commits, fn(commit) { commit.outcome == outcome })
      })
    })
  assert #(outcome, met) == #(outcome, True)
}

pub fn a_year_is_the_last_twelve_known_months_test() {
  let #(app, store) = begin()
  let store = {
    use store, n <- list.fold(numbers(15), store)
    let id = string.inspect(n)
    let record = Record("h", jan + n, n, 0)
    submit(store, id, app.reading, record, Accepted(Changed(1)))
  }
  let year = memory.year(runtime.data(store), "h", before: jan + 14)
  assert list.map(year, fn(m) { m.0 - jan })
    == [13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2]
}
